import AppKit
import CoreGraphics
import TerminalDeckNativeCore

extension NativeMacScreen {
    /// The phone's open is the request. macOS owns the prompt and the person's answer.
    /// 12 Dec (review R15): a refused answer, now or earlier, is a finished "off" state with the way to Settings,
    /// never an endless wait. The next open asks again, and goes live once he has allowed it.
    static func requestRecordingPermission() async throws {
        do {
            try await MacScreenAvailability.requestRecording(granted: { canRecord }, request: { CGRequestScreenCaptureAccess() },
                                                             progress: MacScreenAvailability.progress)
        } catch let failure as MacScreenAvailability.Failure {
            NativeMacScreenIndicator.shared.needsPermission(record: false, control: canControl)
            throw failure
        }
    }
}
