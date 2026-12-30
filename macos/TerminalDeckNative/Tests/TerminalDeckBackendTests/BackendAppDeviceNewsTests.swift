import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Screens page (26 Dec): what the device manager tells the window, and two screens of one phone in one window.
final class BackendAppDeviceNewsTests: XCTestCase, @unchecked Sendable {
    private let id = "ios:11111111-2222-3333-4444-555555555555"

    private func make(state: DeviceState = .init(), listed: Bool = false) -> (BackendAppDeviceManager, PictureSession, BackendAppSessionTestPortClock, Said) {
        let session = PictureSession(id: id), clock = BackendAppSessionTestPortClock(), said = Said()
        let sources = BackendAppDeviceInventorySources(engineDevices: { [] }, diskSimulators: {
            [BackendAppDeviceDiskSimulator(udid: "11111111-2222-3333-4444-555555555555", name: "iPhone", runtime: "", state: state.value)]
        }, avds: { [] }, avdName: { _ in "" })
        let manager = BackendAppDeviceManager(locate: { .available(.init(helper: "/x/TerminalDeckNativeHelper", dataFolder: "/fixture/data")) },
                                              platform: .init(environment: [:], home: "/fixture"), picturesDirectory: { URL(fileURLWithPath: "/fixture") },
                                              clock: clock, sources: sources, makeSession: { _, _ in session })
        return (manager, session, clock, said)
    }
    /// The quiet spell after a change (700 ms) has passed.
    private func quiet(_ clock: BackendAppSessionTestPortClock) async { await settle(); clock.advance(BackendAppDeviceManager.readAheadAfterMilliseconds); await settle() }
    private func settle() async { try? await Task.sleep(nanoseconds: 120_000_000) }

    func testABurstOfChangesIsOneMessage() async throws {
        let (manager, _, clock, said) = make()
        await manager.observe { said.add($0) }
        for _ in 0..<5 { await manager.devicesChanged() }
        await settle(); XCTAssertEqual(said.news, [], "not before it is quiet")
        await quiet(clock)
        XCTAssertEqual(said.news, [.changed])
        clock.advance(10 * 60_000); await settle()
        XCTAssertEqual(said.news, [.changed], "no clock: nothing is said without a change")
        await manager.closeAll()
    }

    func testTheSameListIsNotSaidTwiceAndARealChangeIs() async throws {
        let state = DeviceState(); state.value = "booting"
        let (manager, _, clock, said) = make(state: state)
        await manager.observe { said.add($0) }
        _ = await manager.list()
        await manager.devicesChanged(); await quiet(clock)
        XCTAssertEqual(said.news.count, 1)
        // The file event and the end of the same start: one message.
        await manager.devicesChanged(); await quiet(clock)
        XCTAssertEqual(said.news.count, 1)
        state.value = "ready"
        await manager.devicesChanged(); await quiet(clock)
        XCTAssertEqual(said.news.count, 2, "exactly one more when it is ready")
        await manager.closeAll()
    }

    func testNobodyListeningNothingIsRead() async throws {
        let (manager, _, clock, said) = make()
        await manager.devicesChanged(); await quiet(clock)
        XCTAssertEqual(said.news, [])
        await manager.closeAll()
    }

    func testAUseEndsWithTheIdleMinute() async throws {
        let (manager, _, clock, said) = make()
        await manager.observe { said.add($0) }
        let user = BackendAppDeviceUser(kind: .agent, name: "Claude"), step = BackendAppDeviceStep("tapped “Pay”", from: .init(x: 0.5, y: 0.5))
        _ = try await manager.open(id)
        await manager.used(id, by: user, step)
        XCTAssertEqual(said.used, 1)
        await settle(); clock.advance(59_000); await settle()
        XCTAssertEqual(said.ended, 0)
        await manager.used(id, by: user, step) // used again: the minute starts again
        await settle(); clock.advance(59_000); await settle()
        XCTAssertEqual(said.ended, 0)
        clock.advance(1_000); await settle()
        XCTAssertEqual(said.ended, 1)
        await manager.closeAll()
    }

    func testAUseEndsAtOnceWhenThePhoneIsGone() async throws {
        let (manager, session, clock, said) = make()
        await manager.observe { said.add($0) }
        _ = try await manager.open(id)
        await manager.used(id, by: .init(kind: .hoot, name: "Hoot"), .init("swiped up"))
        await session.disconnect("Shut down."); await settle()
        XCTAssertEqual(said.ended, 1)
        await quiet(clock)
        XCTAssertEqual(said.news.last, .changed, "and the page reads the list once more")
        await manager.closeAll()
    }

    func testTwoScreensOfOneWindowAreTwoWatchersAndNeitherEndsTheOther() async throws {
        let (manager, session, _, _) = make(), view = Sent()
        let window = BackendAppDeviceViewer(id: "app", send: { view.add($0, $1) }, isDestroyed: { false })
        let tile = window.screen("tile"), floating = window.screen("floating")
        XCTAssertNotEqual(tile.id, floating.id); XCTAssertEqual(tile.owner, "app"); XCTAssertEqual(floating.owner, "app")
        XCTAssertEqual(window.screen(nil).id, "app"); XCTAssertEqual(window.screen("").id, "app")
        try await manager.watch(tile, id: id, mode: .on)
        try await manager.watch(floating, id: id, mode: .on)
        try await manager.watch(floating, id: id, mode: .off)
        var on = await session.preview
        XCTAssertTrue(on, "the floating window closed: the tile's picture goes on")
        try await manager.watch(floating, id: id, mode: .on)
        try await manager.watch(tile, id: id, mode: .paused)
        on = await session.preview
        XCTAssertTrue(on, "the page is covered: the floating window's picture goes on")
        XCTAssertEqual(Set(view.tokens), ["tile", "floating"], "each picture says whose it is")
        await manager.forgetViewer("app")
        on = await session.preview
        XCTAssertFalse(on, "the window is gone: both are")
        await manager.closeAll()
    }

    func testAStartingEmulatorIsFoundByTheEmulatorsOwnNote() {
        let notes = ["avd.name=Other\nport.serial=5556\n", "port.serial=5554\navd.name=Pixel_9\navd.id=Pixel_9\n"]
        XCTAssertEqual(BackendAppDeviceRunningEmulators.serial(avd: "Pixel_9", records: notes), "emulator-5554")
        XCTAssertNil(BackendAppDeviceRunningEmulators.serial(avd: "Pixel_7", records: notes))
        XCTAssertNil(BackendAppDeviceRunningEmulators.serial(avd: "Pixel_9", records: ["avd.name=Pixel_9\nport.serial=x"]))
    }

    func testThePageExistsOnlyOnAMacWithADevice() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("screens-home-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let simulators = home.appendingPathComponent("Library/Developer/CoreSimulator/Devices/ABC"), avds = home.appendingPathComponent(".android/avd")
        XCTAssertFalse(BackendAppDeviceListWatch.macHasDevices(home: home.path))
        try FileManager.default.createDirectory(at: simulators, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: avds, withIntermediateDirectories: true)
        XCTAssertFalse(BackendAppDeviceListWatch.macHasDevices(home: home.path), "empty folders are no device")
        try Data().write(to: avds.appendingPathComponent("Pixel_9.ini"))
        XCTAssertTrue(BackendAppDeviceListWatch.macHasDevices(home: home.path))
        try FileManager.default.removeItem(at: avds.appendingPathComponent("Pixel_9.ini"))
        try Data().write(to: simulators.appendingPathComponent("device.plist"))
        XCTAssertTrue(BackendAppDeviceListWatch.macHasDevices(home: home.path))
    }
}

private final class DeviceState: @unchecked Sendable {
    private let lock = NSLock(); private var state = "ready"
    var value: String { get { lock.withLock { state } } set { lock.withLock { state = newValue } } }
}
private final class Said: @unchecked Sendable {
    private let lock = NSLock(); private var rows: [BackendAppDeviceNews] = []
    func add(_ row: BackendAppDeviceNews) { lock.withLock { rows.append(row) } }
    var news: [BackendAppDeviceNews] { lock.withLock { rows } }
    var used: Int { news.filter { if case .used = $0 { return true }; return false }.count }
    var ended: Int { news.filter { if case .ended = $0 { return true }; return false }.count }
}
private final class Sent: @unchecked Sendable {
    private let lock = NSLock(); private var rows: [(String, [NativeRPCValue])] = []
    func add(_ channel: String, _ args: [NativeRPCValue]) { lock.withLock { rows.append((channel, args)) } }
    var tokens: [String] { lock.withLock { rows.filter { $0.0 == "devices:frame" }.compactMap { $0.1.count > 2 ? $0.1[2].string : "none" } } }
}
private actor PictureSession: BackendAppDeviceSessionServing {
    nonisolated let events: AsyncStream<BackendAppDeviceSessionEvent>
    private nonisolated let output: AsyncStream<BackendAppDeviceSessionEvent>.Continuation
    private let id: String
    private(set) var preview = false
    private var closed = false
    init(id: String) { self.id = id; (events, output) = AsyncStream.makeStream(of: BackendAppDeviceSessionEvent.self) }
    private var details: NativeRPCValue { .object([.init("id", .string(id)), .init("name", .string("iPhone"))]) }
    func info() -> NativeRPCValue? { details }
    func screenConfiguration() -> Data? { Data([0x10, 1, 0x64, 0, 0x33]) }
    func isOpen() -> Bool { !closed }
    func open() -> NativeRPCValue { closed = false; return details }
    func setPreview(_ on: Bool) { preview = on }
    func tap(x: Double, y: Double, holdMilliseconds: Double?) {}
    func touch(phase: String, x: Double, y: Double) {}
    func swipe(from: NativeRPCValue, to: NativeRPCValue, durationMilliseconds: Double) {}
    func type(_ text: String) {}
    func key(_ key: String, modifiers: [String]) {}
    func button(_ button: String) {}
    func rotate(to: String?) -> String { to ?? "portrait" }
    func screenshot() -> BackendAppDeviceScreenshot { .init(png: Data("png".utf8), width: 10, height: 20) }
    func foreground() -> NativeRPCValue { .object([]) }
    func elementAt(x: Double, y: Double) -> NativeRPCValue? { nil }
    func tree(scope: String) -> NativeRPCValue { .object([]) }
    func close() { closed = true }
    func disconnect(_ reason: String) { output.yield(.closed(reason)) }
}
