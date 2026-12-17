import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckNative

struct NativeMacScreenTests {
    @Test func lockedScreenKeepsItsPlainRefusal() {
        #expect(throws: NativeRPCError(code: "unavailable", message: "Your Mac is locked. Unlock it to see its screen.")) {
            try NativeMacScreen.requireSessionPictureAccess(state: .locked, record: true)
        }
    }

    @Test func missingRecordingPermissionKeepsItsPlainRefusal() {
        #expect(throws: NativeRPCError(code: "unavailable", message: NativeMacScreen.recordingLine)) {
            try NativeMacScreen.requireSessionPictureAccess(state: .awake, record: false)
        }
    }
}
