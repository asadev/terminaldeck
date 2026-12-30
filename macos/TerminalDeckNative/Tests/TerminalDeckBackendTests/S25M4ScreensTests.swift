import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// f43beadc7ac8: two linked Macs count their requests the same way; a refusal reaches only the view of the Mac that sent it.
struct S25M4ScreensTests {
    private final class Told: @unchecked Sendable {
        private let lock = NSLock(); private var ended: [String] = []
        func take(_ event: BackendRemoteMacEvent) { if case .state("ended", let note) = event { lock.withLock { ended.append(note) } } }
        var notes: [String] { lock.withLock { ended } }
    }
    @Test func aRefusalFromAnotherMacIsNotShownInThisView() async throws {
        let screens = BackendRemoteMacScreens(), told = Told()
        await screens.bind(.init(send: { _, _, _ in }, request: { _, _, _, _ in .null }))
        try await screens.open("mac-b", display: "mac:1", onPicture: { _ in }, onEvent: { told.take($0) })
        func refusal(_ words: String) -> NativeRPCValue {
            .object([.init("t", .string("error")), .init("rid", .string("m2m-watch-1")), .init("message", .string(words))])
        }
        await screens.received("mac-a", refusal("from A"))
        #expect(told.notes.isEmpty)
        await screens.received("mac-b", refusal("from B"))
        #expect(told.notes == ["from B"], "the other Mac's message did not use up the question either")
    }
}
