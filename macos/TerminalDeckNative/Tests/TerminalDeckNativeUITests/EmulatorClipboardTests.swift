import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// 26 Dec 2026: text goes to an emulator's own clipboard only when that emulator cannot reach the Mac's.
@Suite struct EmulatorClipboardTests {
    @Test func onlyTheEmulatorWithoutAWindow() {
        #expect(EmulatorClipboard.isWindowless(program: "/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless"))
        #expect(!EmulatorClipboard.isWindowless(program: "/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64"))
    }
    @Test func aProcessThatIsNotRunningIsNoEmulator() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("td-avd-" + UUID().uuidString + ".noindex", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "port.serial=5554\ngrpc.port=8554\ngrpc.token=t\n".write(to: folder.appendingPathComponent("pid_999999.ini"), atomically: true, encoding: .utf8)
        #expect(EmulatorClipboard.program(serial: "emulator-5554", folder: folder) == nil)
        #expect(EmulatorClipboard.program(serial: "R5CT1", folder: folder) == nil)
    }
    @Test func theAnswersText() {
        var clip = ProtoWriter()
        clip.field(1, string: "مرحبا 👋")
        #expect(EmulatorClipboard.text(clip.data) == "مرحبا 👋")
        #expect(EmulatorClipboard.text(Data()) == "")
    }
}
