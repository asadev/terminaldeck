import AppKit
import ApplicationServices
import CoreMedia
import CoreVideo
import Foundation
import IOKit.pwr_mgt
import ScreenCaptureKit
import SystemConfiguration
import TerminalDeckBackend
import TerminalDeckNativeCore
import notify

/// Runs in the GUI bootstrap session selected by launchd, never inside the system daemon. No password UI is drawn
/// here: events go to macOS's own password field, using the same event posting code as ordinary phone control.
@MainActor final class MacReachAgent {
    private var client: BackendMacReachClient?
    private var captures: [CGDirectDisplayID: MacReachAgentCapture] = [:]
    private var observers: [NSObjectProtocol] = []
    /// Who watches each display, by the name the watch sends with "open" and "close" (empty from an earlier app), so an
    /// open that is asked again after a timeout is never counted twice.
    private var users: [CGDirectDisplayID: [String]] = [:]
    /// The one start under way per display, which every further open joins, and how many opens wait for it.
    private var starting: [CGDirectDisplayID: Task<Void, any Error>] = [:]
    private var opening: [CGDirectDisplayID: Int] = [:]
    private var stops = 0
    /// Listening before the daemon is asked, so no change is missed.
    private let changes = MacReachChanges()
    private var accepted = false
    private var resting = false

    func run() throws {
        _ = NSApplication.shared
        NSApplication.shared.setActivationPolicy(.prohibited)
        let requirement = try BackendMacReachSigning.requirements().helper
        let connection = NSXPCConnection(machServiceName: MacReach.daemonLabel, options: .privileged)
        connection.setCodeSigningRequirement(requirement)
        connection.remoteObjectInterface = NSXPCInterface(with: BackendMacReachRPC.self)
        connection.exportedInterface = NSXPCInterface(with: BackendMacReachRPC.self)
        connection.exportedObject = BackendMacReachRequest { [weak self] command, payload in
            guard let self else { throw Self.unavailable }
            return try await self.handle(command, payload)
        }
        connection.invalidationHandler = { [weak self] in Task { @MainActor in self?.disconnected() } }
        connection.interruptionHandler = { connection.invalidate() }
        connection.resume()
        let client = BackendMacReachClient(connection: connection)
        self.client = client
        Task {
            do {
                _ = try await client.value("agent", .object([.init("loginWindow", .bool(geteuid() == 0))]))
                accepted = true
            } catch let refusal as NativeRPCError where ["helper-unavailable", "helper-unreachable"].contains(refusal.code) { rest() }
            catch { exit(0) }
        }
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            observers.append(DistributedNotificationCenter.default().addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.changedSession() }
            })
        }
    }
    private func disconnected() { if accepted { exit(0) } else { rest() } }
    /// Not wanted here (another user's session, or somebody else is at the screen), or no daemon at all: quitting would only
    /// have launchd start this again five seconds later, for ever. It sleeps until the answer can be another one; then it
    /// quits, and launchd's fresh start asks again. Once an hour at the latest, should a change ever go unheard.
    private func rest() {
        guard !resting else { return }
        resting = true
        client?.close()
        changes.next { exit(0) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3_600) { exit(0) }
    }
    private func changedSession() async {
        // Keep each source object available while its capture is replaced. Empty frames mean “starting”, not “ended”.
        // Clear first so no pre-lock desktop can be presented as a current lock-screen frame.
        let previous = captures
        for capture in previous.values { capture.clear() }
        for (id, capture) in previous {
            await capture.stop()
            guard captures[id] === capture else { continue }
            do {
                try await capture.start()
                if captures[id] !== capture { await capture.stop() }
            } catch { capture.failed() }
        }
    }
    private func handle(_ command: String, _ payload: Data) async throws -> Data {
        guard payload.count <= 65_536 else { throw Self.unavailable }
        if command == "stop-all" {
            stops += 1
            let previous = captures; captures = [:]; users = [:]
            for capture in previous.values { await capture.stop() }
            return Data()
        }
        if command == "rows" { return try NativeRPCValue.object([.init("devices", .array(rows()))]).encodedJSON() }
        if command == "wake" { try await wake(); return try NativeRPCValue.object([.init("ok", .bool(true))]).encodedJSON() }
        let value = try NativeRPCValue.parseJSON(payload)
        let id = try display(value["id"].string ?? "")
        switch command {
        case "open":
            guard CGPreflightScreenCaptureAccess() else {
                throw NativeRPCError(code: "unavailable", message: "Allow Terminal Deck in System Settings → Privacy & Security → Screen Recording on your Mac.")
            }
            try await open(id, viewer: value["viewer"].string ?? "")
            return Data()
        case "cursor":
            guard let capture = captures[id] else { throw Self.unavailable }
            try await capture.showsCursor(value["phone"].bool != true)
            return Data()
        case "frame":
            guard let capture = captures[id] else { throw Self.unavailable }
            return try capture.frame(since: value["since"].number)
        case "close":
            if let index = users[id]?.firstIndex(of: value["viewer"].string ?? "") { users[id]?.remove(at: index) }
            await stopUnwatched(id)
            return Data()
        case "password":
            try BackendMacReachPassword.send(value["password"].string, state: { Self.state })
            return Data()
        case "input":
            guard AXIsProcessTrusted() else {
                throw NativeRPCError(code: "unavailable", message: "Allow Terminal Deck in System Settings → Privacy & Security → Accessibility on your Mac.")
            }
            let input = try BackendMacReachInput.decode(value)
            // The signed caller checks control permission; capture may remain local while locked.
            guard captures[id] != nil || [.locked, .signingIn].contains(Self.state) || macReachIsRelease(input) else { throw Self.unavailable }
            await BackendMacReachInput.post(input, bounds: CGDisplayBounds(id))
            return Data()
        default: throw Self.unavailable
        }
    }
    private func open(_ id: CGDirectDisplayID, viewer: String) async throws {
        opening[id, default: 0] += 1
        var outcome = Result<Void, any Error>.success(())
        do {
            try await started(id)
            // Whoever asked may have given up while the capture started: then nobody watches through this request.
            try Task.checkCancellation()
            guard captures[id] != nil else { throw Self.unavailable }
            if viewer.isEmpty || users[id]?.contains(viewer) != true { users[id, default: []].append(viewer) }
        } catch { outcome = .failure(error) }
        opening[id, default: 1] -= 1
        await stopUnwatched(id)
        try outcome.get()
    }
    private func started(_ id: CGDirectDisplayID) async throws {
        if captures[id] != nil { return }
        if let start = starting[id] { return try await start.value }
        let round = stops
        let start = Task { @MainActor [self] in
            defer { starting[id] = nil }
            let capture = MacReachAgentCapture(display: id)
            try await capture.start()
            // "stop-all" came while it started.
            guard round == stops else { await capture.stop(); throw Self.unavailable }
            captures[id] = capture
        }
        starting[id] = start
        try await start.value
    }
    /// The capture ends with its last viewer, unless an open is still waiting for it.
    private func stopUnwatched(_ id: CGDirectDisplayID) async {
        guard users[id]?.isEmpty != false, opening[id, default: 0] == 0 else { return }
        users[id] = nil; opening[id] = nil
        await captures.removeValue(forKey: id)?.stop()
    }
    static var state: MacReach.State {
        // A LoginWindow agent is root and may have no authenticated-user dictionary yet. Its connected GUI session
        // is the sign-in screen; absence of a signed-in account is not loss of the machine.
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return geteuid() == 0 ? .signingIn : .unreachable }
        return MacReach.state(reachable: true, loginDone: session[kCGSessionLoginDoneKey as String] as? Bool == true,
            locked: session["CGSSessionScreenIsLocked"] as? Bool == true,
            displayAsleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0)
    }
    static func inventory() -> [MacDisplaySelection.Display] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count <= 64 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { id in
            let uuid = CGDisplayCreateUUIDFromDisplayID(id).map { $0.takeRetainedValue() }.flatMap { CFUUIDCreateString(nil, $0) as String? }.flatMap(UUID.init(uuidString:))
            return .init(number: id, uuid: uuid, main: CGDisplayIsMain(id) != 0)
        }
    }
    private func display(_ id: String) throws -> CGDirectDisplayID {
        try MacDisplaySelection.resolve(id, displays: Self.inventory()).number
    }
    private func rows() -> [NativeRPCValue] {
        let state = Self.state
        return Self.inventory().sorted { $0.main && !$1.main }.map { display in
            let bounds = CGDisplayBounds(display.number)
            let at = CGEvent(source: nil)?.location ?? CGPoint(x: bounds.midX, y: bounds.midY)
            let x = min(max((at.x - bounds.minX) / max(1, bounds.width), 0), 1)
            let y = min(max((at.y - bounds.minY) / max(1, bounds.height), 0), 1)
            return .object([.init("pointer", .object([.init("x", .number(x)), .init("y", .number(y)),
                .init("onDisplay", .bool(bounds.contains(at))), .init("width", .number(bounds.width))])),.init("id", .string(display.wireID)), .init("name", .string(display.main ? "This Mac" : "Mac display")),
                .init("platform", .string("mac")), .init("kind", .string("display")), .init("state", .string("ready")),
                .init("screenState", .string(state.rawValue)), .init("runtime", .string("\(Int(bounds.width)) × \(Int(bounds.height))")),
                .init("main", .bool(display.main)), .init("canStart", .bool(false)), .init("canStop", .bool(false)),
                .init("canRotate", .bool(false)), .init("buttons", .array([])), .init("canWatch", .bool(CGPreflightScreenCaptureAccess())),
                .init("canControl", .bool(AXIsProcessTrusted())), .init("note", .string(state == .desktop ? "" : state.words))])
        }
    }
    private func wake() async throws {
        var assertion = IOPMAssertionID(0)
        guard IOPMAssertionDeclareUserActivity("Phone sign-in screen" as CFString, kIOPMUserActiveLocal, &assertion) == kIOReturnSuccess else { throw Self.unavailable }
        defer { IOPMAssertionRelease(assertion) }
        try await Task.sleep(for: .seconds(1))
    }
    nonisolated private static var unavailable: NativeRPCError {
        .init(code: "unavailable", message: "Your Mac's sign-in screen is unavailable right now. Try again.")
    }
}

/// What can change the daemon's answer to a screen agent: another user at the screen, or the daemon itself starting or
/// being set up. Kept for the life of the process.
final class MacReachChanges: @unchecked Sendable {
    private static let notification = "dev.terminaldeck.app.mac-reach.changed"
    private let lock = NSLock()
    private var changed = false
    private var action: (@Sendable () -> Void)?
    private var store: SCDynamicStore?
    private var token: Int32 = 0

    init() {
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        store = SCDynamicStoreCreate(nil, "TerminalDeck mac-reach" as CFString, { _, _, info in
            guard let info else { return }
            Unmanaged<MacReachChanges>.fromOpaque(info).takeUnretainedValue().happened()
        }, &context)
        if let store {
            _ = SCDynamicStoreSetNotificationKeys(store, [SCDynamicStoreKeyCreateConsoleUser(nil)] as CFArray, nil)
            _ = SCDynamicStoreSetDispatchQueue(store, .main)
        }
        notify_register_dispatch(Self.notification, &token, .main) { [weak self] _ in self?.happened() }
    }
    deinit {
        if let store { _ = SCDynamicStoreSetDispatchQueue(store, nil) }
        notify_cancel(token)
    }
    /// The daemon says it is up or was set up. It carries nothing.
    static func post() { notify_post(notification) }
    private func happened() {
        let run = lock.withLock { () -> (@Sendable () -> Void)? in changed = true; return action }
        run?()
    }
    /// Runs `action` at the next change, or now when one came since this was made.
    func next(_ action: @escaping @Sendable () -> Void) {
        let now = lock.withLock { self.action = action; return changed }
        if now { action() }
    }
}

final class MacReachAgentCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let display: CGDirectDisplayID
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "mac-reach.screen", qos: .userInteractive)
    private var stream: SCStream?
    /// The newest picture; it is packed only when it is asked for.
    private var newest: (buffer: CVPixelBuffer, at: Double)?
    private var configuration: SCStreamConfiguration?
    private var problem = false
    init(display: CGDirectDisplayID) { self.display = display }
    @MainActor func start() async throws {
        guard CGPreflightScreenCaptureAccess() else { throw NativeRPCError(code: "unavailable", message: "Screen Recording must be allowed on your Mac.") }
        var assertion: IOPMAssertionID = 0
        let woke = IOPMAssertionDeclareUserActivity("Phone sign-in screen" as CFString, kIOPMUserActiveLocal, &assertion) == kIOReturnSuccess
        defer { if woke { IOPMAssertionRelease(assertion) } }
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        if content.displays.isEmpty, woke {
            try await Task.sleep(for: .seconds(1))
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        }
        guard let screen = content.displays.first(where: { $0.displayID == display }) else {
            throw NativeRPCError(code: "unavailable", message: "macOS isn't making its sign-in screen available. Check the access helper on your Mac, then try again.")
        }
        let configuration = SCStreamConfiguration()
        let factor = min(1, 1920.0 / Double(max(screen.width, screen.height)))
        configuration.width = max(2, Int(Double(screen.width) * factor) / 2 * 2)
        configuration.height = max(2, Int(Double(screen.height) * factor) / 2 * 2)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 20)
        configuration.queueDepth = 3
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = true
        configuration.capturesAudio = false
        let stream = SCStream(filter: SCContentFilter(display: screen, excludingWindows: []), configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        lock.withLock { self.stream = stream; self.configuration = configuration; newest = nil; problem = false }
        do { try await stream.startCapture() } catch { failed(); throw error }
    }
    func showsCursor(_ visible: Bool) async throws {
        guard let pair = lock.withLock({ () -> (SCStream, SCStreamConfiguration)? in
            guard let stream, let configuration else { return nil }
            configuration.showsCursor = visible
            return (stream, configuration)
        }) else { return }
        try await pair.0.updateConfiguration(pair.1)
    }
    /// `since`: the time of the picture the caller already has; empty when there is nothing newer.
    func frame(since: Double?) throws -> Data {
        let picture = try lock.withLock {
            if problem { throw NativeRPCError(code: "unavailable", message: "The Mac sign-in screen stopped. Try again.") }
            return newest
        }
        guard let picture, picture.at != since else { return Data() }
        return try BackendMacReachPixels.encode(picture.buffer, capturedAt: picture.at)
    }
    func clear() { lock.withLock { newest = nil } }
    func failed() { lock.withLock { newest = nil; problem = true } }
    func stop() async {
        let stream = lock.withLock { let value = stream; stream = nil; newest = nil; return value }
        try? await stream?.stopCapture()
    }
    func stream(_ stream: SCStream, didStopWithError error: any Error) { failed() }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid, lock.withLock({ self.stream === stream }),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        // Whole milliseconds, so the time comes back exactly the same in `since`.
        let at = (Date().timeIntervalSince1970 * 1000).rounded()
        // One of the stream's three buffers is held here; the other two keep the pictures coming.
        lock.withLock { if self.stream === stream { newest = (buffer, at) } }
    }
}

/// Cleanup must still release a drag or held key after its last screen viewer has gone away.
func macReachIsRelease(_ input: BackendPhoneDeviceInput) -> Bool {
    switch input {
    case .keyCode(_, down: false, modifiers: _), .mouse(phase: "up", button: _, x: _, y: _, clicks: _), .click(button: _, phase: "up"): return true
    default: return false
    }
}
