import Foundation
import Testing
@testable import TerminalDeckNativeCore

struct ProjectFileRateTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_000)
        func now() -> Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date = date.addingTimeInterval(seconds) } }
    }
    @Test func anOlderServiceKeepsItsSafePaceAfterTheRetryWaitExpires() async throws {
        let clock = Clock()
        let pace = CloudSyncTransferPacer(perSecond: 48, throttledPerSecond: 8,
            now: { clock.now() }, sleep: { clock.advance($0) })
        _ = try await pace.take()
        let fast = try await pace.take()
        #expect(abs(fast - 1 / 48) < 0.0001)
        await pace.slowDown()
        clock.advance(61) // The service's Retry-After has elapsed.
        _ = try await pace.take()
        let began = clock.now()
        for _ in 0..<480 { _ = try await pace.take() }
        #expect(abs(clock.now().timeIntervalSince(began) - 60) < 0.001)
        clock.advance(120)
        _ = try await pace.take()
        let later = try await pace.take()
        #expect(abs(later - 0.125) < 0.0001)
    }
    @Test func ordinaryPacerRetainsItsTemporarySlowdownContract() async throws {
        let clock = Clock()
        let pace = CloudSyncTransferPacer(perSecond: 48, now: { clock.now() }, sleep: { clock.advance($0) })
        await pace.slowDown()
        _ = try await pace.take()
        let slowed = try await pace.take()
        #expect(abs(slowed - 2 / 48) < 0.0001)
        clock.advance(61)
        _ = try await pace.take()
        let recovered = try await pace.take()
        #expect(abs(recovered - 1 / 48) < 0.0001)
    }
}
