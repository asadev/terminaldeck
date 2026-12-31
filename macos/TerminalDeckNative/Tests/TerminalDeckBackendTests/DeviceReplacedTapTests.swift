import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 31 Dec 2026: one Android emulator was closed and another with a different screen started under the same number; the
/// device tools went on tapping with the first one's size (a tap on Screens opened Tasks). The size is the one of the
/// device that is there now, as it is turned now.
@Suite("Taps after another device or a turn")
struct DeviceReplacedTapTests {
    /// adb, with a phone behind it whose screen a test can change.
    private final class Phone: BackendAppSessionCommandExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var shown = (1080, 2400), old = false, silent = false, sent: [[String]] = []
        func show(_ width: Int, _ height: Int) { lock.withLock { shown = (width, height) } }
        /// An Android whose window dump has no `cur=`: upright size and the turn, apart.
        func speaksOld() { lock.withLock { old = true } }
        func saysNothing() { lock.withLock { silent = true } }
        var inputs: [[String]] { lock.withLock { sent } }
        func run(_ command: String, arguments: [String], environment: [String: String], cwd: String,
                 timeoutMilliseconds: Int, maximumBytes: Int) async -> BackendAppSessionCommandResult {
            lock.withLock {
                let words = Array(arguments.dropFirst(2)) // -s <serial>
                func answer(_ text: String) -> BackendAppSessionCommandResult { .init(stdout: text, exitCode: 0) }
                if words == ["get-state"] { return answer("device\n") }
                if words.dropFirst().first == "input" { sent.append(Array(words.dropFirst(2))); return answer("") }
                if silent { return .init(stderr: "cmd: Can't find service: window", exitCode: 20) }
                if words == ["shell", BackendAppDeviceAndroidParsing.screenQuestion] {
                    return old ? .init(exitCode: 1) : answer("  Display: mDisplayId=0\n    init=1080x2400 420dpi cur=\(shown.0)x\(shown.1) app=\(shown.0)x\(shown.1)\n")
                }
                if words == ["shell", "wm", "size"] { return answer("Physical size: \(min(shown.0, shown.1))x\(max(shown.0, shown.1))\n") }
                if words == ["shell", "dumpsys", "input"] { return answer("  SurfaceOrientation: \(shown.0 > shown.1 ? 1 : 0)\n") }
                return answer("")
            }
        }
        func detach(_ command: String, arguments: [String], environment: [String: String], cwd: String) async throws {}
    }

    private func with(_ work: (BackendAppDeviceOwnAndroid, Phone) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("td-devtap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let tools = root.appendingPathComponent("sdk/platform-tools")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let adb = tools.appendingPathComponent("adb")
        // Only the recorder is a real process: one picture of 1080 x 2400, then nothing more, as a still screen.
        let bytes = Self.video.map { "\\" + String($0, radix: 8).leftPadded(3) }.joined()
        try Data("#!/bin/sh\ncase \"$*\" in *screenrecord*) printf '\(bytes)'; exec /bin/sleep 30;; esac\n".utf8).write(to: adb)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adb.path)
        let phone = Phone()
        let platform = BackendAppDevicePlatform(environment: ["ANDROID_HOME": root.appendingPathComponent("sdk").path, "PATH": ""],
                                                home: root.path, executor: phone)
        try await work(BackendAppDeviceOwnAndroid(id: "android:emulator-5554", platform: platform), phone)
    }

    @Test func aTapUsesTheScreenThatIsThereNow() async throws {
        try await with { driver, phone in
            _ = try await driver.open()
            try await driver.tap(x: 1, y: 1, holdMilliseconds: nil)
            phone.show(720, 1280)   // another emulator, same number
            try await driver.tap(x: 1, y: 1, holdMilliseconds: nil)
            try await driver.swipe(fromX: 0, fromY: 0, toX: 1, toY: 1, durationMilliseconds: 300)
            #expect(phone.inputs == [["tap", "1079", "2399"], ["tap", "719", "1279"], ["swipe", "0", "0", "719", "1279", "300"]])
        }
    }

    @Test func aScreenTurnedByAnAppIsTappedAsItIsTurned() async throws {
        for old in [false, true] {
            try await with { driver, phone in
                if old { phone.speaksOld() }
                _ = try await driver.open()
                phone.show(2400, 1080)
                try await driver.tap(x: 1, y: 1, holdMilliseconds: nil)
                phone.show(1080, 2400)
                try await driver.tap(x: 1, y: 1, holdMilliseconds: nil)
                #expect(phone.inputs == [["tap", "2399", "1079"], ["tap", "1079", "2399"]])
            }
        }
    }

    @Test func oneFingerKeepsItsScreenAndTheNextOneReadsAgain() async throws {
        try await with { driver, phone in
            try await driver.touch(phase: "down", x: 1, y: 1)
            phone.show(720, 1280)
            try await driver.touch(phase: "move", x: 1, y: 1)
            try await driver.touch(phase: "up", x: 1, y: 1)
            try await driver.touch(phase: "down", x: 1, y: 1)
            #expect(phone.inputs.map { Array($0.suffix(2)) } == [["1079", "2399"], ["1079", "2399"], ["1079", "2399"], ["719", "1279"]])
        }
    }

    @Test func aScreenThatCannotBeMeasuredGetsNoGuessedTap() async throws {
        try await with { driver, phone in
            phone.saysNothing()
            await #expect(throws: BackendAppSessionError.self) { try await driver.tap(x: 0.5, y: 0.5, holdMilliseconds: nil) }
            #expect(phone.inputs.isEmpty)
        }
    }

    @Test func theDevicesOwnDisplayIsRead() {
        typealias P = BackendAppDeviceAndroidParsing
        #expect(P.screen("  Display: mDisplayId=2\n    init=100x200 cur=100x200\n  Display: mDisplayId=0 (organized)\n    init=1080x2400 420dpi base=720x1600 280dpi cur=1600x720 app=1600x656")
            .map { [$0.width, $0.height] } == [1600, 720])
        #expect(P.screen("init=1080x2400 420dpi cur=1080x2400 app=1080x2337").map { [$0.width, $0.height] } == [1080, 2400])
        #expect(P.screen("mDisplayId=0\ncur=0x0") == nil)
        #expect(P.screen("") == nil)
    }

    // MARK: The person's hand on the recorder's picture

    /// A video header for 1080 x 2400 (made with ffmpeg) and the start of a picture.
    private static let video: [UInt8] = [
        0, 0, 0, 1, 0x67, 0x64, 0x00, 0x32, 0xAC, 0xD9, 0x40, 0x44, 0x01, 0x2D, 0xE5, 0xF0, 0x11, 0x00, 0x00, 0x03, 0x00, 0x01, 0x00, 0x00, 0x03, 0x00, 0x32, 0x0F, 0x18, 0x31, 0x96,
        0, 0, 0, 1, 0x68, 0xEB, 0xE3, 0xCB, 0x22, 0xC0, 0, 0, 0, 1, 0x65, 0x88, 0x84, 0x00, 0x33]

    /// Android's recorder keeps its picture's size when the phone turns and draws the turned screen smaller in its middle:
    /// 2400 x 1080 in a picture of 1080 x 2400 is 486 high, from 957 to 1443.
    @Test func aTurnedPhoneIsTappedWhereThePictureShowsIt() async throws {
        try await with { driver, phone in
            let id = "android:emulator-5554", context = NativeRPCContext(caller: .nativeApp, ownerID: "devtap-test")
            let platform = BackendAppDevicePlatform(environment: [:], home: "/fixture")
            let manager = BackendAppDeviceManager(locate: { .available(.init(helper: nil, dataFolder: nil)) }, platform: platform,
                                                  picturesDirectory: { URL(fileURLWithPath: "/fixture") },
                                                  makeSession: { engine, id in BackendAppDeviceSession(engine: engine, id: id, platform: platform, driver: driver) })
            let channels = BackendAppDeviceChannels(manager: manager, authorizeMutation: { _ in })
            func hand(_ x: Double, _ y: Double) async throws {
                _ = try await channels.invoke("devices:tap", args: [.string(id), .number(x), .number(y)], context: context)
            }
            let (packets, sink) = AsyncStream.makeStream(of: Data.self)
            let live = Task { defer { sink.finish() }; try await driver.pictures { sink.yield($0) } }
            var first = packets.makeAsyncIterator()
            let header = try #require(await first.next())
            #expect(BackendAppDeviceH264.size(avcC: header.dropFirst()) == CGSize(width: 1080, height: 2400))

            try await hand(1, 1)
            phone.show(2400, 1080)
            try await hand(0, 957.0 / 2400)                                        // the shown screen's top left
            try await hand(0.5, 0.5)
            try await hand(1, 1443.0 / 2400)                                       // its bottom right
            try await hand(0.5, 0.1)                                               // the black above it: its top edge
            try await manager.tap(id, x: 0, y: 957.0 / 2400, holdMilliseconds: nil) // a tool measures across the screen
            #expect(phone.inputs.map { Array($0.suffix(2)) } == [["1079", "2399"], ["0", "0"], ["1200", "540"], ["2399", "1079"], ["1200", "0"], ["0", "430"]])

            live.cancel()
            _ = await live.result
            try await hand(0, 957.0 / 2400)                                        // the recorder's picture is gone: another picture, whole
            #expect(phone.inputs.last == ["tap", "0", "430"])
            await manager.closeAll()
        }
    }

    // MARK: What was opened goes with its device

    private final class Desk: @unchecked Sendable {
        private let lock = NSLock()
        private var name = "Small", listed = true, made = 0
        func plug(_ avd: String?) { lock.withLock { listed = avd != nil; name = avd ?? name } }
        var avd: String { lock.withLock { name } }
        var rows: [NativeRPCValue] {
            lock.withLock { listed ? [BackendAppDeviceAndroidParsing.row(.init(serial: "emulator-5554", state: "device", model: "sdk_gphone64_arm64"))] : [] }
        }
        func opened() { lock.withLock { made += 1 } }
        var sessions: Int { lock.withLock { made } }
    }

    @Test func anotherEmulatorUnderTheSameNumberIsOpenedAnew() async throws {
        try await with { driver, _ in
            let desk = Desk(), id = "android:emulator-5554"
            let platform = BackendAppDevicePlatform(environment: [:], home: "/fixture")
            let sources = BackendAppDeviceInventorySources(engineDevices: { desk.rows }, diskSimulators: { [] }, avds: { [] }, avdName: { _ in desk.avd })
            let manager = BackendAppDeviceManager(locate: { .available(.init(helper: nil, dataFolder: nil)) }, platform: platform,
                                                  picturesDirectory: { URL(fileURLWithPath: "/fixture") }, sources: sources,
                                                  makeSession: { engine, id in desk.opened(); return BackendAppDeviceSession(engine: engine, id: id, platform: platform, driver: driver) })
            _ = await manager.list(); _ = try await manager.open(id)
            await manager.devicesChanged(); _ = await manager.list(); _ = try await manager.open(id)
            #expect(desk.sessions == 1, "the same emulator stays open")
            desk.plug("Large")
            await manager.devicesChanged(); _ = await manager.list(); _ = try await manager.open(id)
            #expect(desk.sessions == 2, "another one under its number")
            desk.plug(nil)
            await manager.devicesChanged(); _ = await manager.list()
            desk.plug("Large")
            await manager.devicesChanged(); _ = await manager.list(); _ = try await manager.open(id)
            #expect(desk.sessions == 3, "closed and started again")
            await manager.closeAll()
        }
    }
}

private extension String {
    func leftPadded(_ length: Int) -> String { String(repeating: "0", count: max(0, length - count)) + self }
}
