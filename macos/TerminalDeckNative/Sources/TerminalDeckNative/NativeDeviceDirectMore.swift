import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

// What the device tools need from the app's window beyond a tap and a swipe (`BackendAppDeviceDirectMore`, 26 Dec 2026):
// two fingers and hold-then-drag on the path the phone panel uses for the person, a word each time a device drew (for
// devices_steps and devices_find's wait), an emulator's own clipboard, and which phones the person has open himself.

extension DeviceDirectInputs {
    /// The phone panels, tabs and floating windows that are open (never the pictures of the Screens page).
    static let hisViews = NSHashTable<NativeSimulatorModel>.weakObjects()

    static func installMore() {
        BackendAppDeviceDirectMore.shared.install(.init(
            play: { id, steps in await DeviceDirectInputs.shared.play(id, steps) },
            pictures: { id in await DeviceDirectInputs.shared.pictures(id) },
            copy: { id, text in try await EmulatorClipboard.set(id, text) },
            his: { await MainActor.run { Set(DeviceDirectInputs.hisViews.allObjects.compactMap(\.openDevice)) } }))
    }

    // MARK: Gestures

    /// How long an emulator's control port may take to be ready for a gesture.
    static let emulatorReadyWithin: Double = 8

    func play(_ id: String, _ steps: [BackendAppDeviceTouchStep]) async -> DeviceToolDirect.Answer {
        guard let last = steps.last else { return .sent }
        let lasts = Duration.milliseconds(Int(last.atMs) + 50)
        if id.hasPrefix("ios:"), UUID(uuidString: String(id.dropFirst(4))) != nil {
            let busy = "The simulator’s input helper could not take this now, so nothing was sent. Try again in a moment, or restart the simulator (the command xcrun simctl shutdown \(id.dropFirst(4)), then devices_open)."
            return await through(String(id.dropFirst(4)), miss: { .refused(busy) }) { source, _ in
                guard source.playFromTool(steps) else { return .refused(busy) }
                try? await Task.sleep(for: lasts)
                return .sent
            }
        }
        guard id.hasPrefix("android:emulator-") else { return .engine } // a phone on a cable: adb only
        let source = EmulatorDirectSource(serial: String(id.dropFirst("android:".count)))
        defer { source.stop() }
        let (ready, found) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(1))
        source.onSurface = { _ in found.yield(true) }
        source.onEnded = { _ in found.finish() }
        let alarm = Task { try? await Task.sleep(for: .seconds(Self.emulatorReadyWithin)); found.finish() }
        defer { alarm.cancel() }
        source.start()
        var ends = ready.makeAsyncIterator()
        // A turned screen's fingers go adb's way.
        guard await ends.next() == true, source.playFromTool(steps) else { return .engine }
        try? await Task.sleep(for: lasts)
        return .sent
    }

    // MARK: When the picture changes

    /// One word each time the device drew something; nil when it has no direct screen here. The stream ends with its
    /// reader (its screen is closed then) or with the screen itself.
    func pictures(_ id: String) -> AsyncStream<Void>? {
        let kind = id.hasPrefix("ios:") ? "simulator" : "emulator", platform = id.hasPrefix("ios:") ? "ios" : "android"
        guard DeviceDirect.enabled, let target = DeviceDirectTarget(id: id, platform: platform, kind: kind) else { return nil }
        let source: any DeviceDirectSource
        switch target {
        case .iosSimulator(let udid): source = SimDirectSource(udid: udid)
        case .androidEmulator(let serial): source = EmulatorDirectSource(serial: serial)
        }
        let (changes, found) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        source.onSurface = { _ in found.yield() }
        source.onFrame = { found.yield() }
        source.onEnded = { _ in found.finish() }
        let held = DeviceDirectHeld(source)
        found.onTermination = { _ in Task { @MainActor in held.source.stop() } }
        source.start()
        return changes
    }
}

/// Keeps the screen that a wait reads alive for as long as it is read.
@MainActor private final class DeviceDirectHeld {
    let source: any DeviceDirectSource
    init(_ source: any DeviceDirectSource) { self.source = source }
}

/// An Android emulator's own clipboard, by its control port (`setClipboard`). Only on an emulator without a window: its
/// program (`qemu-system-…-headless`) has no code for the Mac's clipboard at all (checked 26 Dec 2026 on emulator
/// 36.5.10: it imports neither Qt's QClipboard nor NSPasteboard). The one with a window shares its clipboard with the
/// Mac's, so there it is refused: a tool never touches the person's clipboard.
enum EmulatorClipboard {
    static let mostBytes = 15_000

    static func isWindowless(program: String) -> Bool { (program as NSString).lastPathComponent.hasSuffix("-headless") }

    /// The program that runs this emulator, from its own discovery file.
    static func program(serial: String, folder: URL? = nil) -> String? {
        guard let console = EmulatorDiscovery.consolePort(serial: serial) else { return nil }
        let running = folder ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/TemporaryItems/avd/running", isDirectory: true)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: running.path)) ?? [] {
            guard let pid = EmulatorDiscovery.pid(fileName: name), let text = try? String(contentsOf: running.appendingPathComponent(name), encoding: .utf8),
                  EmulatorDiscovery(ini: text)?.consolePort == console else { continue }
            var path = [CChar](repeating: 0, count: 4_096)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            return String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        }
        return nil
    }

    private static func refused(_ why: String) -> NativeRPCError { .init(code: "device-refused", message: why) }

    /// Puts the text there and answers what was there before.
    static func set(_ id: String, _ text: String) async throws -> String {
        let serial = String(id.dropFirst("android:".count))
        guard Data(text.utf8).count <= mostBytes else { throw refused("That text is too long for the emulator's clipboard. Send it in parts.") }
        guard let program = program(serial: serial), let found = EmulatorDirectSource.discovery(serial: serial) else {
            throw refused("This emulator has no control port to reach its clipboard, so nothing was changed. Plain ASCII text still types.")
        }
        guard isWindowless(program: program) else {
            throw refused("This emulator runs in a window of its own, which shares its clipboard with the person's Mac, so nothing was changed. Plain ASCII text still types; an emulator that Terminal Deck started takes any text.")
        }
        let connection = try await Task.detached { try EmulatorGRPC.connect(port: found.grpcPort, token: found.token) { _ in } }.value
        defer { DispatchQueue.global(qos: .utility).async { connection.close("Closed.") } }
        let before = try await call(connection, "getClipboard", Data())
        var clip = ProtoWriter()
        clip.field(1, string: text) // ClipData.text
        _ = try await call(connection, "setClipboard", clip.data)
        return self.text(before)
    }
    /// `ClipData { string text = 1 }`.
    static func text(_ message: Data) -> String {
        var reader = ProtoReader(message)
        while let field = reader.next() { if field.number == 1, case .bytes(let bytes) = field.value { return String(decoding: bytes, as: UTF8.self) } }
        return ""
    }
    /// One question and its answer. A call that ends without one was refused by the emulator.
    private static func call(_ connection: EmulatorGRPC, _ method: String, _ message: Data) async throws -> Data {
        let (answers, found) = AsyncStream.makeStream(of: Data.self)
        connection.call(method, message: message, last: true, onMessage: { found.yield($0) }, onEnd: { _ in found.finish() })
        let alarm = Task { try? await Task.sleep(for: .seconds(6)); found.finish() }
        defer { alarm.cancel() }
        for await answer in answers { return answer }
        throw refused("The emulator did not answer about its clipboard, so nothing was typed.")
    }
}
