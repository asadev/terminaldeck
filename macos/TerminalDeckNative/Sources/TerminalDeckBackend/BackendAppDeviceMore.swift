import Foundation
import TerminalDeckNativeCore

// Testing an app on a simulator or emulator without an AI session on the Mac (Asad, 26 Dec 2026: "do all of the gaps",
// "give as much as possible capabilities"). What the device tools ask of the device service beyond the first set: more
// finger gestures, the app under test, its log and its crash, the phone's own settings, and a call when its picture
// changed. One request type, so a session's own scoped service forwards all of it through one checked door.

/// One moment of a gesture: where the fingers are (one or two, fractions of the screen), or that they lift there.
public struct BackendAppDeviceTouchStep: Equatable, Sendable {
    public struct Finger: Equatable, Sendable {
        public let x: Double, y: Double
        public init(_ x: Double, _ y: Double) { self.x = min(max(x, 0), 1); self.y = min(max(y, 0), 1) }
    }
    public let atMs: Double
    public let fingers: [Finger]
    public let up: Bool
    public init(atMs: Double, fingers: [Finger], up: Bool) { self.atMs = atMs; self.fingers = fingers; self.up = up }
}

/// The gestures a plain tap or swipe cannot make.
public enum BackendAppDeviceGesture: Equatable, Sendable {
    case doubleTap(x: Double, y: Double)
    /// Hold the finger still first (what picks a row up), then move it.
    case drag(fromX: Double, fromY: Double, toX: Double, toY: Double, holdMs: Int, ms: Int)
    /// Two fingers around a point; `apart`: they move away from each other (the picture gets larger).
    case pinch(x: Double, y: Double, apart: Bool, ms: Int)

    static let stepMs = 16.0
    static let near = 0.05, far = 0.28

    public var steps: [BackendAppDeviceTouchStep] {
        typealias Finger = BackendAppDeviceTouchStep.Finger
        /// From one place of the fingers to another in even steps, and up at the end.
        func path(after start: Double, _ ms: Double, _ at: (Double) -> [Finger]) -> [BackendAppDeviceTouchStep] {
            let count = max(8, Int((ms / Self.stepMs).rounded()))
            var steps = (1...count).map { BackendAppDeviceTouchStep(atMs: start + ms * Double($0) / Double(count), fingers: at(Double($0) / Double(count)), up: false) }
            // Still for a moment before it lifts: a drag ends where it was asked to, never as a flick.
            steps.append(.init(atMs: start + ms + 80, fingers: at(1), up: false))
            steps.append(.init(atMs: start + ms + 96, fingers: at(1), up: true))
            return steps
        }
        switch self {
        case let .doubleTap(x, y):
            let finger = [Finger(x, y)]
            return [.init(atMs: 0, fingers: finger, up: false), .init(atMs: 60, fingers: finger, up: true),
                    .init(atMs: 180, fingers: finger, up: false), .init(atMs: 240, fingers: finger, up: true)]
        case let .drag(fromX, fromY, toX, toY, holdMs, ms):
            return [.init(atMs: 0, fingers: [Finger(fromX, fromY)], up: false)]
                + path(after: Double(holdMs), Double(ms)) { [Finger(fromX + (toX - fromX) * $0, fromY + (toY - fromY) * $0)] }
        case let .pinch(x, y, apart, ms):
            // Up and down the screen, where a phone has the most room; kept whole on the screen around the point.
            let far = max(min(Self.far, y - 0.04, 0.96 - y), Self.near + 0.03)
            func fingers(_ part: Double) -> [Finger] {
                let reach = apart ? Self.near + (far - Self.near) * part : far - (far - Self.near) * part
                return [Finger(x, y - reach), Finger(x, y + reach)]
            }
            return [.init(atMs: 0, fingers: fingers(0), up: false)] + path(after: 0, Double(ms), fingers)
        }
    }
    public var durationMs: Double { steps.last?.atMs ?? 0 }
}

/// What the device tools ask beyond the first set of calls. `NativeRPCValue` in, `NativeRPCValue` out.
public enum BackendAppDeviceRequest: Sendable {
    case gesture(BackendAppDeviceGesture)
    /// Text an Android emulator's keyboard cannot type, by its own clipboard and Paste.
    case paste(String)
    case app(BackendAppDeviceApps.Order)
    case apps
    case log(BackendAppDeviceLog.Question)
    /// The newest crash of `app` (nil: of any app that was installed) since a moment; `.null` when there is none.
    case crash(app: String?, since: Date?)
    case set(BackendAppDeviceSettings.Change)
}

public extension BackendDeckToolsMachinesDeviceService {
    func more(_ id: String, _ request: BackendAppDeviceRequest) async throws -> NativeRPCValue {
        throw BackendDeckToolsMachinesShared.refused("This computer cannot do that on \(id).")
    }
    func pictures(_ id: String) async -> AsyncStream<Void>? { nil }
    func users() async -> [String: BackendAppDeviceUser] { [:] }
    func hisDevices() async -> Set<String> { [] }
    func recording(_ id: String, _ on: Bool, by user: BackendAppDeviceUser) async {}
    func create(_ order: BackendAppDeviceCreate.Order) async throws -> NativeRPCValue {
        throw BackendDeckToolsMachinesShared.refused("This computer cannot make a new simulator.")
    }
}

/// What only the app's own window can do for the device tools: the way a finger takes in the phone panel, a word when
/// the picture changed, the emulator's own clipboard, and which devices the person has open himself. Installed at
/// launch (`DeviceDirectInputs`); without it the tools use the device's own commands or say what they cannot do.
public final class BackendAppDeviceDirectMore: @unchecked Sendable {
    public struct Routes: Sendable {
        public let play: @Sendable (_ id: String, _ steps: [BackendAppDeviceTouchStep]) async -> DeviceToolDirect.Answer
        public let pictures: @Sendable (_ id: String) async -> AsyncStream<Void>?
        /// Text onto the clipboard of an Android emulator that cannot reach the Mac's; answers what was there before.
        public let copy: @Sendable (_ id: String, _ text: String) async throws -> String
        public let his: @Sendable () async -> Set<String>
        public init(play: @escaping @Sendable (String, [BackendAppDeviceTouchStep]) async -> DeviceToolDirect.Answer,
                    pictures: @escaping @Sendable (String) async -> AsyncStream<Void>?,
                    copy: @escaping @Sendable (String, String) async throws -> String,
                    his: @escaping @Sendable () async -> Set<String>) {
            self.play = play; self.pictures = pictures; self.copy = copy; self.his = his
        }
    }
    public static let shared = BackendAppDeviceDirectMore()
    private let lock = NSLock()
    private var installed: Routes?
    public init() {}
    public func install(_ routes: Routes?) { lock.withLock { installed = routes } }
    var routes: Routes? { lock.withLock { installed } }

    /// true: played on the device; false: the device's own commands may try. A refusal is thrown in its words.
    func play(_ id: String, _ gesture: BackendAppDeviceGesture) async throws -> Bool {
        guard let routes else { return false }
        let steps = gesture.steps, answer: DeviceToolDirect.Answer
        do {
            answer = try await BackendAppDeviceDeadline.run(within: 30 + gesture.durationMs / 1_000, "The device's input helper") {
                await routes.play(id, steps)
            }
        } catch is BackendAppDeviceDeadline.Expired {
            throw BackendDeckToolsMachinesShared.refused("The device's input helper did not answer in time, so this may or may not have reached the device. Look at the screen before trying it again.")
        }
        switch answer {
        case .sent: return true
        case .engine: return false
        case .refused(let why): throw BackendDeckToolsMachinesShared.refused(why)
        }
    }
}

extension BackendAppDeviceManager {
    /// Everything `BackendAppDeviceRequest` can ask, on the device itself. Gestures are the tool service's.
    func more(_ id: String, _ request: BackendAppDeviceRequest) async throws -> NativeRPCValue {
        switch request {
        case .gesture: throw BackendDeckToolsMachinesShared.refused("This device cannot be sent that gesture.")
        case .paste(let text):
            guard BackendAndroidScreenRecord.serial(id)?.hasPrefix("emulator-") == true, let routes = BackendAppDeviceDirectMore.shared.routes else {
                throw BackendDeckToolsMachinesShared.refused("This device takes plain ASCII text only, and this text has other characters in it. Nothing was typed.")
            }
            let before = try await routes.copy(id, text)
            // The emulator hands it to Android's own clipboard; no message says when it is there.
            try await Task.sleep(for: .milliseconds(500))
            try await BackendAppDeviceApps(platform: platform, id: id).adb(["shell", "input", "keyevent", "279"], "The text could not be pasted into the field.", timeout: 15_000)
            // What was typed does not stay on the phone's clipboard.
            try await Task.sleep(for: .seconds(1))
            _ = try? await routes.copy(id, before)
            return .null
        case .apps: return try await BackendAppDeviceApps(platform: platform, id: id).installed()
        case .app(let order):
            let answer = try await BackendAppDeviceApps(platform: platform, id: id).carry(out: order)
            if let app = order.app, app.lowercased() != "settings", !order.uninstall { underTest[id] = .init(app: app, since: Date()) }
            return answer
        case .log(var question):
            if question.app == nil { question.app = await appUnderTest(id) }
            if question.since == nil { question.since = underTest[id].flatMap { $0.app == question.app ? $0.since : nil } }
            return try await BackendAppDeviceLog(platform: platform, id: id).lines(question)
        case .crash(let app, let since):
            return try await BackendAppDeviceLog(platform: platform, id: id).crash(app: app, since: since)
        case .set(var change):
            if change.app == nil { change.app = await appUnderTest(id) }
            return try await BackendAppDeviceSettings(platform: platform, id: id).apply(change)
        }
    }
    /// The app devices_open_app last opened here, else the one in front.
    private func appUnderTest(_ id: String) async -> String? {
        if let app = underTest[id]?.app { return app }
        let front = try? await foreground(id)["app"].string
        return front.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Says it each time the device's picture changed, from the device's own picture stream. The window's direct
    /// screen first (only speaks when the device draws); the panel's fallback pictures when there is none.
    func pictures(_ id: String) async -> AsyncStream<Void>? {
        let direct = await BackendAppDeviceDirectMore.shared.routes?.pictures(id)
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { found in
            let task = Task { [weak self] in
                if let direct { for await _ in direct { found.yield() } }
                if !Task.isCancelled, let packets = await self?.packetChanges(id) { for await _ in packets { found.yield() } }
                found.finish()
            }
            found.onTermination = { _ in task.cancel() }
        }
    }
    /// The panel's own stream for a device without a direct screen; a still that is the same as the last one is no change.
    private func packetChanges(_ id: String) async -> AsyncStream<Void>? {
        let (changes, found) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let last = BackendAppDeviceLastPacket()
        let viewer = BackendAppDeviceViewer(id: "tool-wait-" + UUID().uuidString, send: { _, arguments in
            if arguments.count > 1, case .bytes(let packet) = arguments[1], last.isNew(packet) { found.yield() }
        }, isDestroyed: { false })
        do { try await watch(viewer, id: id, mode: .on) } catch { return nil }
        found.onTermination = { [weak self] _ in Task { try? await self?.watch(viewer, id: id, mode: .off) } }
        return changes
    }
}
private final class BackendAppDeviceLastPacket: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Data?
    func isNew(_ packet: Data) -> Bool { lock.withLock { if last == packet { return false }; last = packet; return true } }
}

extension BackendAppDeviceToolService {
    public func more(_ id: String, _ request: BackendAppDeviceRequest) async throws -> NativeRPCValue {
        guard case .gesture(let gesture) = request else { return try await manager.more(id, request) }
        _ = try await manager.open(id) // a device that is off says so in its own words
        if try await BackendAppDeviceDirectMore.shared.play(id, gesture) { return .null }
        try await BackendAppDeviceApps(platform: manager.platform, id: id).gesture(gesture)
        return .null
    }
    public func pictures(_ id: String) async -> AsyncStream<Void>? { await manager.pictures(id) }
    public func users() async -> [String: BackendAppDeviceUser] { await manager.users() }
    public func hisDevices() async -> Set<String> { await BackendAppDeviceDirectMore.shared.routes?.his() ?? [] }
    public func recording(_ id: String, _ on: Bool, by user: BackendAppDeviceUser) async { await manager.recording(id, on, by: user) }
    public func create(_ order: BackendAppDeviceCreate.Order) async throws -> NativeRPCValue { try await manager.create(order) }
}

/// Counts the changes of a device's picture, so a wait reads the screen only after one (never by the clock).
actor BackendAppDeviceChanges {
    private(set) var count = 0
    /// The stream ended by itself: nothing will say when the picture changes any more.
    private(set) var ended = false
    private var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var reader: Task<Void, Never>?

    func follow(_ stream: AsyncStream<Void>?) {
        guard let stream else { ended = true; return }
        reader = Task { [weak self] in
            for await _ in stream { await self?.changed() }
            await self?.over()
        }
    }
    func stop() { reader?.cancel(); reader = nil; wakeAll() }
    private func changed() { count += 1; wakeAll() }
    private func over() { ended = true; wakeAll() }
    private func wakeAll() { let all = waiting; waiting = [:]; for one in all.values { one.resume() } }
    private func wake(_ key: UUID) { waiting.removeValue(forKey: key)?.resume() }

    /// Until the count is past `seen`, or `seconds` went by. true: the picture changed.
    @discardableResult func next(after seen: Int, within seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while count <= seen, !Task.isCancelled {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return false }
            let key = UUID()
            let alarm = Task { [weak self] in try? await Task.sleep(for: .seconds(left)); await self?.wake(key) }
            await withTaskCancellationHandler {
                await withCheckedContinuation { waiting[key] = $0; if Task.isCancelled { wake(key) } }
            } onCancel: { Task { await self.wake(key) } }
            alarm.cancel()
        }
        return count > seen
    }
    /// The picture has been still for `quiet` seconds (or `most` went by: a video never is).
    func settled(quiet: Double, most: Double) async {
        let deadline = Date().addingTimeInterval(most)
        while !Task.isCancelled, deadline.timeIntervalSinceNow > 0 {
            guard await next(after: count, within: min(quiet, max(deadline.timeIntervalSinceNow, 0.01))) else { return }
        }
    }
}
