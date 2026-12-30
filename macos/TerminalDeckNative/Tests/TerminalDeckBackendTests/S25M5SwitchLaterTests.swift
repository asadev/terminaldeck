import Foundation
import Testing
@testable import TerminalDeckBackend

/// 25 Dec: a switch at the next message that fails keeps the message, and Ctrl-J is a line break.
@Suite("S25 M5: switch at my next message")
struct S25M5SwitchLaterTests {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var writes: [(session: String, data: String)] = []
        private var attempts = 0
        func write(_ session: String, _ data: String) { lock.withLock { writes.append((session, data)) } }
        func data(to session: String) -> [String] { lock.withLock { writes.filter { $0.session == session }.map(\.data) } }
        func attempt() -> Int { lock.withLock { attempts += 1; return attempts } }
    }
    private func register(failing: Int) -> (BackendSessionSwitchDeferred, Recorder) {
        let recorder = Recorder()
        let hooks = BackendSessionSwitchDeferred.Hooks(
            subject: { _, _ in (name: "Work", inPlace: false) },
            perform: { _, _ in
                if recorder.attempt() <= failing { throw BackendSessionFailure.unsupported("Work is not signed in.") }
                return "replacement"
            },
            status: { _ in .waiting }, write: { recorder.write($0, $1) }, sleep: { _ in })
        return (BackendSessionSwitchDeferred.forTesting(hooks, emit: { _ in }), recorder)
    }

    @Test func aFailedSwitchKeepsTheWholeMessageForTheNextOne() async throws {
        let (owner, recorder) = register(failing: 1)
        _ = try await owner.arm(sessionID: "s1", accountID: "b")
        try await owner.typed(sessionID: "s1", data: "fix the login page\r"); await owner.waitForIdle(sessionID: "s1")
        #expect(recorder.data(to: "replacement").isEmpty)
        _ = try await owner.arm(sessionID: "s1", accountID: "b")
        try await owner.typed(sessionID: "s1", data: " thanks\r"); await owner.waitForIdle(sessionID: "s1")
        #expect(recorder.data(to: "replacement") == ["fix the login page thanks", "\r"])
    }
    @Test func aLineBreakDoesNotCutTheMessageAndIsLeftForHimToSend() async throws {
        let (owner, recorder) = register(failing: 0)
        _ = try await owner.arm(sessionID: "s1", accountID: "b")
        try await owner.typed(sessionID: "s1", data: "first\nsecond"); await owner.waitForIdle(sessionID: "s1")
        #expect(recorder.data(to: "s1") == ["first\nsecond"]); #expect(recorder.data(to: "replacement").isEmpty)
        try await owner.typed(sessionID: "s1", data: "\r"); await owner.waitForIdle(sessionID: "s1")
        #expect(recorder.data(to: "replacement") == ["first\nsecond"])
    }
}
