import CoreGraphics
import Foundation
import ImageIO
import Testing
import TerminalDeckNativeCore
import UniformTypeIdentifiers
@testable import TerminalDeckBackend

/// The phone's Devices page (31 Oct): the Mac's simulators and emulators over the real host and a paired phone, with a
/// fake device engine: the list, a live watch (H.264 on a fake direct link, 3 Nov: the only way), input in order, Look
/// only refused for driving, and an annotated still drawn here and delivered.
@Suite("Phone devices over the real host", .serialized)
struct PhoneDevicesHostTests {
    private actor Wire {
        var frames: [NativeRPCValue] = []
        func receive(_ text: String) throws { frames.append(try NativeRPCValue.parseJSON(Data(text.utf8))) }
        /// What came on the (fake) direct link.
        func linked(_ value: NativeRPCValue) { frames.append(value) }
        func rows(_ type: String) -> [NativeRPCValue] { frames.filter { $0["t"].string == type } }
    }
    private actor Engine {
        var inputs: [BackendPhoneDeviceInput] = []
        var powered: [(String, Bool)] = []
        var delivered: [BackendPhoneDeviceAnnotation] = []
        var streamsStopped = 0
        var macViewers: [[BackendPhoneMacViewer]] = []
        var inputIDs: [String] = []
        var wakePermissions: [Bool] = []
        var lists = 0
        func listed() { lists += 1 }
        struct Touch: Equatable, Sendable { var id: String; var phase: String; var x: Double; var y: Double }
        var touches: [Touch] = []
        var directTouch = true
        func touched(_ id: String, _ phase: String, _ x: Double, _ y: Double) -> Bool { touches.append(.init(id: id, phase: phase, x: x, y: y)); return directTouch }
        func clearTouches() { touches = [] }
        func setDirect(_ on: Bool) { directTouch = on }
        func captureRequest() { wakePermissions.append(MacScreenAvailability.mayWake) }
        func viewers(_ value: [BackendPhoneMacViewer]) { macViewers.append(value) }
        func inputTo(_ id: String, _ value: BackendPhoneDeviceInput) { inputIDs.append(id); inputs.append(value) }
        func input(_ value: BackendPhoneDeviceInput) { inputs.append(value) }
        func power(_ id: String, _ on: Bool) { powered.append((id, on)) }
        func deliver(_ value: BackendPhoneDeviceAnnotation) { delivered.append(value) }
        func stopped() { streamsStopped += 1 }
    }
    /// A screen that draws a new picture every time it is asked (raw pixels for the video encoder).
    private actor FakeStream: BackendPhoneDeviceStream {
        let engine: Engine
        let noisy: Bool
        let encodes: Bool
        var count = 0
        var stopped = false
        init(engine: Engine, noisy: Bool = false, encodes: Bool = true) { self.engine = engine; self.noisy = noisy; self.encodes = encodes }
        func pixels(within seconds: Double) async -> BackendPhoneDevicePixelsAnswer {
            guard !stopped else { return .ended }
            guard encodes else { return .unsupported }
            count += 1
            try? await Task.sleep(for: .milliseconds(30))
            let image = noisy ? PhoneDevicesHostTests.noise(width: 1600, height: 1000) : PhoneDevicesHostTests.picture(shade: count)
            guard let buffer = VideoPipelineTests.buffer(image) else { return .unchanged }
            return .pixels(.init(buffer, capturedAt: Date().timeIntervalSince1970 * 1_000))
        }
        func endReason() -> String { "gone" }
        func stop() async { if !stopped { stopped = true; await engine.stopped() } }
    }

    static func picture(shade: Int, width: Int = 390, height: Int = 844) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: CGFloat(shade % 10) / 10, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }
    /// A desktop-sized picture that does not compress (a fake Mac screen full of detail).
    static func noise(width: Int, height: Int) -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        var seed: UInt32 = 12345
        // Detail in 3-pixel blocks, like small text: hard to compress, but not pure noise.
        for row in 0..<height { for col in 0..<width where row % 3 == 0 && col % 3 == 0 {
            seed = seed &* 1664525 &+ 1013904223
            let value = UInt8(truncatingIfNeeded: seed >> 24)
            for dy in 0..<min(3, height - row) { for dx in 0..<min(3, width - col) { for c in 0..<3 { bytes[((row + dy) * width + col + dx) * 4 + c] = value } } }
        } }
        let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        return context.makeImage()!
    }

    static func png(_ image: CGImage) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil); CGImageDestinationFinalize(destination)
        return data as Data
    }

    private static let rows = NativeRPCValue.object([.init("available", .bool(true)), .init("devices", .array([
        .object([.init("id", .string("ios:11111111-2222-3333-4444-555555555555")), .init("name", .string("iPhone 17")), .init("platform", .string("ios")),
                 .init("kind", .string("simulator")), .init("state", .string("ready")), .init("runtime", .string("iOS 27.0")),
                 .init("canBoot", .bool(false)), .init("canShutDown", .bool(true)), .init("canRotate", .bool(true)),
                 .init("buttons", .array([.string("home"), .string("lock")]))]),
        .object([.init("id", .string("avd:Scratch_Pixel")), .init("name", .string("Scratch Pixel")), .init("platform", .string("android")),
                 .init("kind", .string("emulator")), .init("state", .string("shutdown")), .init("canBoot", .bool(true))]),
    ]))])
    nonisolated(unsafe) private static var leases: [NativeRPCSubscription] = []
    private static let iphone = "ios:11111111-2222-3333-4444-555555555555"
    private static let macDisplay = "mac:1"
    private static let macRow = NativeRPCValue.object([.init("id", .string(macDisplay)), .init("name", .string("Studio Mac")), .init("platform", .string("mac")),
        .init("kind", .string("display")), .init("state", .string("ready")), .init("runtime", .string("3024 × 1964")), .init("canWatch", .bool(true)),
        .init("canControl", .bool(true)), .init("note", .string(""))])

    private func connect(level: BackendINT2PhoneAccessLevel, extra: [BackendRemoteHostFeature] = [], linked: Bool = true,
                         encodes: Bool = true, macPermission: (@Sendable () async throws -> Void)? = nil) async throws -> (BackendRemoteHost, BackendPhoneDevices.Installation, Wire, Engine, UUID, BackendRemoteTrustStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("SIMS-" + UUID().uuidString)
        let trust = BackendRemoteTrustStore(directory: dir.appendingPathComponent("remote"))
        try await trust.open()
        let offer = try await trust.createPairingOffer()
        let device = try await trust.redeem(offer.token, name: "Phone", address: "fixture", publicKey: nil)
        try await trust.approve(device.device.id, kind: .mine)
        try await trust.setPhoneAccess(device.device.id, level: level)
        let clock = INT2PhoneHostClock()
        let host = BackendRemoteHost(trust: trust, manager: BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in }), state: NativeStateStore(),
            home: dir.path, hostName: "Fixture", appVersion: "test", privateRoots: [], sleep: { try await clock.sleep($0) }, clock: { clock.now() })
        let engine = Engine(), wire = Wire()
        let shotPNG = Self.png(Self.picture(shade: 3, width: 1170, height: 2532))
        var source = BackendPhoneDevices.Source(
            list: { await engine.listed(); return Self.rows },
            power: { id, on in await engine.power(id, on); return .object([.init("ok", .bool(true)), .init("id", .string("android:emulator-5560"))]) },
            stream: { id, _ in
                if id.hasPrefix("mac:") {
                    try await macPermission?()
                    await engine.captureRequest()
                    await MacScreenAvailability.progress(MacScreenAvailability.waking)
                }
                return FakeStream(engine: engine, noisy: id.hasPrefix("mac:"), encodes: encodes)
            },
            input: { id, value in await engine.inputTo(id, value) },
            shot: { id in
                if id.hasPrefix("mac:") { await engine.captureRequest() }
                return .init(png: shotPNG, width: 1170, height: 2532)
            },
            deliver: { value in await engine.deliver(value); return "Sent to Hoot." },
            visibleSessions: { _ in ["s-chat-1"] },
            send: { [weak host] id, message in try await host?.sendToConnection(id, message: message) },
            macRows: { [Self.macRow] }, phoneName: { _ in "Asad's iPhone" }, macViewers: { await engine.viewers($0) },
            inspect: { _ in Self.inspection },
            attachedSessions: { [Self.iphone: ["s-chat-1", "s-not-this-phones"]] })
        if linked { PhoneScreenFixtures.link(&source) { value in await wire.linked(value) } }
        source.touch = { id, phase, x, y in await engine.touched(id, phase, x, y) }
        let installation = try await BackendPhoneDevices.install(on: host, source: source)
        // The lease is kept for the test's life: a dropped lease takes its features away again.
        if !extra.isEmpty { Self.leases.append(try await host.installFeatures(ownerID: "fixture.extra", features: extra, connectionClosed: { _ in })) }
        try await host.start()
        let timer = clock.scheduled.value() + 1
        let id = try #require(await host.accept(.init(address: "fixture", send: { try await wire.receive($0) }, close: { _, _ in })))
        await clock.scheduled.wait(timer)
        let hello = NativeRPCValue.object([.init("t", .string("hello")), .init("protocol", .number(1)), .init("token", .string(device.credential)),
            .init("device", .object([.init("name", .string("Phone")), .init("platform", .string("ios"))])), .init("capabilities", .array([.string("device.access")]))])
        await host.receive(id, text: String(decoding: try hello.encodedJSON(), as: UTF8.self))
        try await waitFor { await wire.rows("welcome").count == 1 }
        return (host, installation, wire, engine, id, trust, dir)
    }

    /// A device that is slow to answer (a cable phone's screenshot): its first picture comes only when it is let go, and
    /// then says that the screen ended.
    private actor SlowStream: BackendPhoneDeviceStream {
        let slow: Bool
        var released = false, asked = false, answered = false
        init(slow: Bool) { self.slow = slow }
        func release() { released = true }
        func pixels(within seconds: Double) async -> BackendPhoneDevicePixelsAnswer {
            asked = true
            guard slow else { try? await Task.sleep(for: .milliseconds(20)); return .unchanged }
            while !released { await Task.detached { try? await Task.sleep(for: .milliseconds(5)) }.value }
            answered = true
            return .ended
        }
        func endReason() -> String { "gone" }
        func stop() {}
    }
    private actor Streams {
        var made: [SlowStream] = []
        func next() -> SlowStream { let stream = SlowStream(slow: made.isEmpty); made.append(stream); return stream }
    }

    /// A phone opens the same screen again while the closed view's worker still waits for a picture: what that worker says
    /// afterwards never ends the new view.
    @Test func aClosedViewsWorkerNeverEndsTheNewView() async throws {
        let streams = Streams(), wire = Wire(), context = Self.ownPhone()
        var source = BackendPhoneDevices.Source(list: { Self.rows }, power: { _, _ in .null }, stream: { _, _ in await streams.next() },
            input: { _, _ in }, shot: { _ in throw CancellationError() }, deliver: { _ in "" }, visibleSessions: { _ in [] },
            send: { _, message in try await wire.receive(try BackendRemoteProtocol.serialize(message)) })
        PhoneScreenFixtures.link(&source) { value in await wire.linked(value) }
        let devices = BackendPhoneDevices(source: source)
        func say(_ text: String) async throws {
            guard case .message(let message) = BackendRemoteProtocol.parseClientMessage(text) else { Issue.record("refused: \(text)"); return }
            _ = try await devices.handle(message, context: context)
        }
        try await say(#"{"t":"sims.watch","id":"\#(Self.iphone)","fps":15,"video":["h264"]}"#)
        try await waitFor { await streams.made.first?.asked == true }
        try await say(#"{"t":"sims.unwatch","id":"\#(Self.iphone)"}"#)
        try await say(#"{"t":"sims.watch","id":"\#(Self.iphone)","fps":15,"video":["h264"]}"#)
        try await waitFor { let made = await streams.made; guard made.count == 2 else { return false }; return await made[1].asked }
        let old = try #require(await streams.made.first)
        await old.release()
        try await waitFor { await old.answered }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await devices.watching().elements?.count == 1, "the new view is still there")
        #expect(await wire.rows("sims.state").contains { $0["state"].string == "ended" } == false)
        await devices.stopAll()
    }

    /// A phone closes a moving screen at the instant its worker asks the link how full it is: the worker ends (it lets go
    /// of the screen) instead of waiting for an ack nobody will send.
    @Test func aViewClosedWhileTheLinkIsAskedLeavesNoWorkerBehind() async throws {
        actor Link {
            var watching = false, asked = false, open = false
            /// The first ask is the watch itself; the next is its worker's.
            func ask() async { guard watching else { watching = true; return }; asked = true; while !open { await Task.detached { try? await Task.sleep(for: .milliseconds(5)) }.value } }
            func release() { open = true }
        }
        final class Kept: @unchecked Sendable { weak var screen: PhoneScreenFixtures.ScriptedScreen? }
        let link = Link(), kept = Kept(), context = Self.ownPhone()
        var source = BackendPhoneDevices.Source(list: { Self.rows }, power: { _, _ in .null }, stream: { _, _ in
                let screen = PhoneScreenFixtures.ScriptedScreen()
                await screen.set(Self.picture(shade: 1))
                kept.screen = screen
                return screen
            }, input: { _, _ in }, shot: { _ in throw CancellationError() }, deliver: { _ in "" }, visibleSessions: { _ in [] }, send: { _, _ in })
        source.linkVideo = { _ in await link.ask(); return .init(reliableOnly: false) }
        let devices = BackendPhoneDevices(source: source)
        func say(_ text: String) async throws {
            guard case .message(let message) = BackendRemoteProtocol.parseClientMessage(text) else { Issue.record("refused: \(text)"); return }
            _ = try await devices.handle(message, context: context)
        }
        try await say(#"{"t":"sims.watch","id":"\#(Self.iphone)","fps":15,"video":["h264"]}"#)
        try await waitFor { await link.asked }
        try await say(#"{"t":"sims.unwatch","id":"\#(Self.iphone)"}"#)
        await link.release()
        try await waitFor { kept.screen == nil }
    }

    /// A still taken for Annotate leaves the memory when its time is over, without another still.
    @Test func aStillIsDroppedWhenItsTimeIsOver() async throws {
        let picture = Self.png(Self.picture(shade: 2))
        let devices = BackendPhoneDevices(source: .init(list: { Self.rows }, power: { _, _ in .null }, stream: { _, _ in SlowStream(slow: false) },
            input: { _, _ in }, shot: { _ in .init(png: picture, width: 390, height: 844) }, deliver: { _ in "" }, visibleSessions: { _ in [] },
            send: { _, _ in }))
        await devices.keepStills(milliseconds: 300)
        _ = try await devices.shot(rid: "s1", id: Self.iphone)
        #expect(await devices.stills.count == 1)
        try await waitFor { await devices.stills.isEmpty }
    }

    /// A device that is gone (every screenshot fails) ends the view, also when it is asked in slices too short for three
    /// tries; one good screenshot in between starts the count again.
    @Test func screenshotsThatKeepFailingEndTheViewAcrossShortSlices() async throws {
        actor Shots {
            var tries = 0
            func take(goodAt: Int?) throws -> Data {
                tries += 1
                if tries == goodAt { return Data([1, 2, 3]) }
                throw NativeRPCError(code: "gone", message: "The device is gone.")
            }
        }
        func triesUntilEnded(goodAt: Int?) async throws -> Int {
            let shots = Shots()
            let stream = BackendPhoneDeviceStillStream(interval: 20) { try await shots.take(goodAt: goodAt) }
            for _ in 0..<50 {
                if case .ended = await stream.pixels(within: 0) { return await shots.tries }
                try await Task.sleep(for: .milliseconds(30))
            }
            throw NativeRPCError(code: "fixture-timeout", message: "The view never ended.")
        }
        #expect(try await triesUntilEnded(goodAt: nil) == 3)
        #expect(try await triesUntilEnded(goodAt: 3) == 6)
    }

    private static func ownPhone(_ connection: UUID = UUID()) -> BackendRemoteHostContext {
        .init(connectionID: connection, deviceID: "phone-1", kind: .mine, address: "fixture", peerPublicKey: nil, claimedCapabilities: [],
              reach: .init(kind: .mine, unrestricted: true, folders: [], accounts: nil, drivesWindows: true), phoneAccess: .full)
    }

    /// Item 56: a running emulator is listed under both its running id and its AVD alias, so the phone's row (the
    /// running id) finds the session it is attached to.
    @Test func attachedSessionsAreFoundUnderEveryIdADeviceGoesBy() {
        let map = BackendUIGSessionSimulatorAttachments.sessionsByDevice(
            [("android:emulator-5554", "s-1"), ("ios:ABC", "s-2"), ("avd:Pixel_Tablet", "s-3")],
            aliases: ["android:emulator-5554": "avd:ASAD_Pixel8", "android:emulator-5556": "avd:Pixel_Tablet"])
        #expect(map["android:emulator-5554"] == ["s-1"])
        #expect(map["avd:ASAD_Pixel8"] == ["s-1"])
        #expect(map["ios:ABC"] == ["s-2"])
        #expect(map["android:emulator-5556"] == ["s-3"], "attached by its AVD name, found by its running id")
    }

    static let inspection = BackendPhoneDeviceInspection(elements: [
        .init(role: "button", name: "Sign in", identifier: "login.signIn", x: 0.1, y: 0.8, width: 0.8, height: 0.06),
        .init(role: "text field", name: "Email", x: 0.1, y: 0.4, width: 0.8, height: 0.05),
    ], app: "Fixture", screen: "Login")

    /// Devices-fix (31 Oct, Asad: "annotate by inspection mode"): a still asked with `inspect` is followed by the
    /// elements to pick; the picks come back by number, in order, and reach the delivery with the drawing.
    @Test func annotateWithPickedElements() async throws {
        let (host, installation, wire, engine, id, trust, dir) = try await connect(level: .work)
        defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
        await host.receive(id, text: #"{"t":"sims.shot","rid":"s1","id":"\#(Self.iphone)","inspect":true}"#)
        try await waitFor { await !wire.rows("sims.elements").isEmpty }
        let shot = try #require(await wire.rows("sims.shot").first)
        let elements = try #require(await wire.rows("sims.elements").first)
        #expect(elements["rid"].string == "s1" && elements["shot"] == shot["shot"])
        #expect(elements["elements"].elements?.map { $0["n"].string ?? "" } == ["Sign in", "Email"])
        #expect(elements["elements"].elements?.first?["i"].string == "login.signIn")
        #expect(elements["screen"].string == "Login")
        let token = try #require(shot["shot"].string)
        await host.receive(id, text: ##"{"t":"sims.annotate","rid":"a1","id":"\##(Self.iphone)","shot":"\##(token)","to":"hoot","note":"#1 is cut off, #2 too small","marks":[],"picks":[0,1]}"##)
        try await waitFor { await !wire.rows("sims.sent").isEmpty }
        let delivered = try #require(await engine.delivered.first)
        #expect(delivered.picks.map(\.name) == ["Sign in", "Email"])
        #expect(delivered.screen == "Login" && delivered.app == "Fixture")

        // A pick that is not on the still is refused (a repeated one is a malformed frame: BackendRemoteProtocol refuses it).
        await host.receive(id, text: #"{"t":"sims.annotate","rid":"a2","id":"\#(Self.iphone)","shot":"\#(token)","to":"hoot","marks":[],"picks":[5]}"#)
        try await waitFor { await wire.rows("error").contains { $0["rid"].string == "a2" } }
        #expect(await engine.delivered.count == 1, "no second delivery from a refused pick")
        #expect(throws: BackendRemoteProtocolFailure.self) {
            try BackendRemoteProtocol.parseSims(BackendRemoteReader(try NativeRPCValue.parseJSON(Data(#"{"t":"sims.annotate","rid":"a3","id":"ios:A","shot":"0f1e2d3c","to":"hoot","marks":[],"picks":[1,1]}"#.utf8)), type: "sims.annotate"))
        }

        // An older phone (no inspect) gets no elements frame.
        let before = await wire.rows("sims.elements").count
        await host.receive(id, text: #"{"t":"sims.shot","rid":"s2","id":"\#(Self.iphone)"}"#)
        try await waitFor { await wire.rows("sims.shot").count == 2 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await wire.rows("sims.elements").count == before)
    }

    /// What Pick offers from an element tree: named or actionable elements on the screen, not the app or a window.
    @Test func elementsFromATree() {
        func node(_ ref: String, _ role: String, _ label: String?, _ x: Double, _ y: Double, _ w: Double, _ h: Double, children: [DeviceNode] = []) -> DeviceNode {
            DeviceNode(ref: ref, role: role, label: label, frame: NormRect(x: x, y: y, width: w, height: h), children: children)
        }
        let root = node("app", "AXApplication", "Fixture", 0, 0, 1, 1, children: [
            node("win", "AXWindow", "Main", 0, 0, 1, 1, children: [
                node("b1", "AXButton", "Sign in", 0.1, 0.8, 0.8, 0.06),
                node("g1", "AXGroup", nil, 0.1, 0.3, 0.8, 0.3),
                node("off", "AXButton", "Gone", 1.2, 0.3, 0.1, 0.1),
                node("t1", "AXStaticText", "Welcome", 0.1, 0.1, 0.5, 0.04),
            ]),
        ])
        let picks = BackendPhoneDevices.elements(from: root)
        #expect(picks.map(\.name) == ["Sign in", "Welcome"])
        #expect(picks.first?.role == "button")
    }

    @Test func listWatchAckInputAndAnnotate() async throws {
        let (host, installation, wire, engine, id, trust, dir) = try await connect(level: .work)
        defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
        let offered = await wire.rows("welcome").first?["capabilities"].elements ?? []
        #expect(offered.contains(.string("sims")), "the Mac offers its devices to its owner's phone")

        await host.receive(id, text: #"{"t":"sims.list","rid":"l1"}"#)
        try await waitFor { await !wire.rows("sims.rows").isEmpty }
        let list = try #require(await wire.rows("sims.rows").first)
        #expect(list["rid"].string == "l1")
        #expect(list["devices"].elements?.map { $0["name"].string ?? "" } == ["Studio Mac", "iPhone 17", "Scratch Pixel"], "this Mac first, then running devices")
        #expect(list["devices"].elements?.last?["canStart"].bool == true)
        // Item 45: each device says which of this phone's sessions it is attached to; never another phone's sessions.
        let iphoneRow = list["devices"].elements?.first { $0["id"].string == Self.iphone }
        #expect(iphoneRow?["sessions"].elements == [.string("s-chat-1")])
        #expect(list["devices"].elements?.last?["sessions"].elements == [])

        // Watching: told it opens, then live, then H.264 on the link — a keyframe first, then (acked) more.
        await host.receive(id, text: #"{"t":"sims.watch","id":"\#(Self.iphone)","maxWidth":390,"quality":60,"fps":24,"video":["h264"]}"#)
        try await waitFor { await !wire.rows("sims.video").isEmpty }
        let states = await wire.rows("sims.state").map { $0["state"].string ?? "" }
        #expect(states.prefix(2) == ["opening", "live"])
        let first = try #require(await wire.rows("sims.video").first)
        #expect(first["key"].bool == true && first["sps"].string != nil, "the first frame on the link is a keyframe")
        #expect((Data(base64Encoded: first["data"].string ?? "")?.count ?? 0) > 100)
        await host.receive(id, text: #"{"t":"sims.ack","id":"\#(Self.iphone)","seq":\#(Int(first["seq"].number ?? 1))}"#)
        try await waitFor { await wire.rows("sims.video").count >= 2 }

        // Input in the order it came.
        await host.receive(id, text: #"{"t":"sims.input","rid":"i1","id":"\#(Self.iphone)","do":"tap","x":0.5,"y":0.25}"#)
        await host.receive(id, text: #"{"t":"sims.input","rid":"i2","id":"\#(Self.iphone)","do":"button","button":"home"}"#)
        await host.receive(id, text: #"{"t":"sims.input","rid":"i3","id":"\#(Self.iphone)","do":"type","text":"héllo"}"#)
        try await waitFor { await engine.inputs.count == 3 }
        #expect(await engine.inputs == [.tap(x: 0.5, y: 0.25, holdMilliseconds: nil), .button("home"), .type("héllo")])

        // A still, marked on the phone and drawn here at full size, then delivered.
        await host.receive(id, text: #"{"t":"sims.shot","rid":"s1","id":"\#(Self.iphone)"}"#)
        try await waitFor { await !wire.rows("sims.shot").isEmpty }
        let shot = try #require(await wire.rows("sims.shot").first)
        #expect(shot["w"].number == 1170 && shot["h"].number == 2532)
        let token = try #require(shot["shot"].string)
        await host.receive(id, text: #"{"t":"sims.annotate","rid":"a1","id":"\#(Self.iphone)","shot":"\#(token)","to":"hoot","note":"This button is cut off","marks":[{"c":0,"p":[0.1,0.1,0.5,0.5,0.9,0.2]}]}"#)
        try await waitFor { await !wire.rows("sims.sent").isEmpty }
        let sent = try #require(await wire.rows("sims.sent").first)
        #expect(sent["ok"].bool == true && sent["message"].string == "Sent to Hoot.")
        let delivered = try #require(await engine.delivered.first)
        #expect(delivered.note == "This button is cut off" && delivered.width == 1170 && delivered.to == "hoot")
        #expect(BackendPhoneDevices.image(delivered.png)?.width == 1170)

        // A chat the phone does not see is refused.
        await host.receive(id, text: #"{"t":"sims.annotate","rid":"a2","id":"\#(Self.iphone)","shot":"\#(token)","to":"s-other","marks":[]}"#)
        try await waitFor { await wire.rows("error").contains { $0["rid"].string == "a2" } }

        // Starting a device answers with the fresh list and the id it runs as.
        await host.receive(id, text: #"{"t":"sims.power","rid":"p1","id":"avd:Scratch_Pixel","on":true}"#)
        try await waitFor { await wire.rows("sims.rows").contains { $0["rid"].string == "p1" } }
        #expect(await wire.rows("sims.rows").first { $0["rid"].string == "p1" }?["started"].string == "android:emulator-5560")
        #expect(await engine.powered.first?.1 == true)

        // Unwatch stops the stream.
        await host.receive(id, text: #"{"t":"sims.unwatch","id":"\#(Self.iphone)"}"#)
        try await waitFor { await engine.streamsStopped == 1 }
        #expect(await installation.devices.watching().elements?.isEmpty == true)
    }

    /// 9 Nov (Asad: "streaming simulator from ios app is too slow … but mac screen streaming is good and fast"): a
    /// simulator goes at this Mac's pace (the phones still ask 15 a second, at most 24 before), up to the Mac's 60, and a
    /// watch now rechecks the running state, so a stopped device cannot open from a cached row.
    @Test func aSimulatorGoesAtTheMacsPaceAndRechecksTheListedRow() async throws {
        let (host, installation, wire, engine, id, trust, dir) = try await connect(level: .full)
        defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
        await host.receive(id, text: #"{"t":"sims.list","rid":"l1"}"#)
        try await waitFor { await !wire.rows("sims.rows").isEmpty }
        let lists = await engine.lists
        await host.receive(id, text: #"{"t":"sims.watch","rid":"w1","id":"\#(Self.iphone)","maxWidth":1080,"quality":60,"fps":15,"video":["h264"]}"#)
        try await waitFor { await !wire.rows("sims.video").isEmpty }
        #expect(await engine.lists > lists, "the watch rechecked the device instead of trusting the last list")
        #expect(await installation.devices.pace(Self.iphone) == BackendPhoneDevices.devicePace)
        await host.receive(id, text: #"{"t":"sims.watch","rid":"w2","id":"\#(Self.iphone)","maxWidth":1080,"quality":60,"fps":60,"video":["h264"]}"#)
        try await waitFor { await installation.devices.pace(Self.iphone) == 60 }
        guard case .message(let watch) = BackendRemoteProtocol.parseClientMessage(#"{"t":"sims.watch","id":"ios:A","maxWidth":1080,"quality":60,"fps":45,"video":["h264"]}"#),
              case .message(let fast) = BackendRemoteProtocol.parseClientMessage(#"{"t":"sims.watch","id":"ios:A","maxWidth":1080,"quality":60,"fps":500,"video":["h264"]}"#) else {
            Issue.record("refused"); return
        }
        #expect(watch["fps"].number == 45 && fast["fps"].number == 60, "a device is no longer held at 24; 60 at most")
    }

    /// 9 Nov (Asad: "when i use it it moves slow"): a finger on a simulator as it moves (`sims.touch`, offered in the
    /// welcome): down, the moves and up reach the device's direct input in order; a finger put down at the edge starts
    /// AT the edge once it moves inward; a gesture the direct input cannot take goes as a swipe or a tap on lifting.
    @Test func aFingerOnASimulatorGoesAsItMoves() async throws {
        let (host, installation, wire, engine, id, trust, dir) = try await connect(level: .full)
        defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
        let offered = await wire.rows("welcome").first?["capabilities"].elements ?? []
        #expect(offered.contains(.string("sims.touch")), "the Mac offers a finger on its devices")
        func touch(_ phase: String, _ x: Double, _ y: Double) async {
            await host.receive(id, text: #"{"t":"sims.touch","id":"\#(Self.iphone)","phase":"\#(phase)","x":\#(x),"y":\#(y)}"#)
        }
        await touch("down", 0.5, 0.5); await touch("move", 0.5, 0.45); await touch("move", 0.5, 0.4); await touch("up", 0.5, 0.4)
        try await waitFor { await engine.touches.last?.phase == "up" }
        let steps = await engine.touches
        #expect(steps.first == .init(id: Self.iphone, phase: "down", x: 0.5, y: 0.5))
        #expect(steps.last(where: { $0.phase == "move" })?.y == 0.4, "the newest move is never left out")
        #expect(steps.last == .init(id: Self.iphone, phase: "up", x: 0.5, y: 0.4))
        #expect(await engine.inputs.isEmpty, "nothing went the slow way")

        await engine.clearTouches()
        await touch("down", 0.5, 0.985); await touch("move", 0.5, 0.8); await touch("up", 0.5, 0.6)
        try await waitFor { await engine.touches.last?.phase == "up" }
        #expect(await engine.touches.first == .init(id: Self.iphone, phase: "down", x: 0.5, y: 1), "put down at the bottom edge, moving up: starts AT the edge")

        await engine.setDirect(false)
        await touch("down", 0.2, 0.2); await touch("move", 0.2, 0.4); await touch("up", 0.2, 0.6)
        try await waitFor { await !engine.inputs.isEmpty }
        let swipe = await engine.inputs.last
        guard case let .swipe(fromX, fromY, toX, toY, ms)? = swipe else { Issue.record("not a swipe: \(String(describing: swipe))"); return }
        #expect(fromX == 0.2 && fromY == 0.2 && toX == 0.2 && toY == 0.6 && ms >= 120)
        await touch("down", 0.3, 0.3); await touch("up", 0.3, 0.3)
        try await waitFor { await engine.inputs.count == 2 }
        #expect(await engine.inputs.last == .tap(x: 0.3, y: 0.3, holdMilliseconds: nil))
    }

    /// Reviewer, 31 Oct: a real Mac said push and activity in no welcome (they were missing from the host's table of
    /// required messages). A Full-control phone is now offered every phone-round capability.
    @Test func aFullControlPhoneIsOfferedEveryPhoneRoundCapability() async throws {
        let push = BackendPhonePush(file: nil, host: .init(mayHear: { _, _ in true }, relay: { nil }, post: { _, _, _ in (200, Data()) }, macName: "Fixture"))
        func stub(_ capability: String, _ messages: Set<String>) -> BackendRemoteHostFeature {
            .init(capability: capability, messageTypes: messages, policy: .grantedDevice) { _, _ in [] }
        }
        let extra = [await push.feature(), stub(BackendPhoneActivity.capability, BackendPhoneActivity.messages),
                     stub("git.write", BackendPhoneChanges.writeMessages)]
        let (host, installation, wire, _, _, trust, dir) = try await connect(level: .full, extra: extra)
        defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
        let offered = Set((await wire.rows("welcome").first?["capabilities"].elements ?? []).compactMap(\.string))
        for name in ["push", "activity", "sims", "git.write"] { #expect(offered.contains(name), "welcome lacks \(name): \(offered.sorted())") }
    }

    @Test func lookOnlyMayWatchButNotDrive() async throws {
        let (host, installation, wire, engine, id, trust, dir) = try await connect(level: .look)
        defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
        await host.receive(id, text: #"{"t":"sims.list","rid":"l1"}"#)
        try await waitFor { await !wire.rows("sims.rows").isEmpty }
        await host.receive(id, text: #"{"t":"sims.input","rid":"i1","id":"\#(Self.iphone)","do":"tap","x":0.5,"y":0.5}"#)
        await host.receive(id, text: #"{"t":"sims.power","rid":"p1","id":"\#(Self.iphone)","on":false}"#)
        try await waitFor { await wire.rows("error").count >= 2 }
        let inputs = await engine.inputs, powered = await engine.powered
        #expect(inputs.isEmpty && powered.isEmpty)
    }

    @Test func wakePermissionAndProgressFollowLiveAndStillRequests() async throws {
        for level in [BackendINT2PhoneAccessLevel.work, .full] {
            let (host, installation, wire, engine, id, trust, dir) = try await connect(level: level)
            defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
            await host.receive(id, text: #"{"t":"sims.watch","rid":"wake-live","id":"mac:1","maxWidth":1600,"quality":70,"video":["h264"]}"#)
            try await waitFor { await !wire.rows("sims.video").isEmpty }
            #expect(await wire.rows("sims.state").contains { $0["state"].string == "opening" && $0["note"].string == MacScreenAvailability.waking })
            await host.receive(id, text: #"{"t":"sims.shot","rid":"sleep-still","id":"mac:1"}"#)
            try await waitFor { await engine.wakePermissions.count == 2 }
            #expect(await engine.wakePermissions == [level == .full, level == .full])
        }
    }

    /// Review R15 (12 Dec): macOS refusing Screen Recording (now, or remembered from earlier) ends the phone's open as
    /// off, with the Mac's Settings page named, instead of "Waiting for permission on the Mac" for ever; the next open
    /// asks again and goes live once allowed.
    @Test func aRefusedScreenRecordingRequestEndsTheOpenAsOff() async throws {
        final class Permission: @unchecked Sendable { var granted = false; var requests = 0 }
        let permission = Permission()
        let (host, installation, wire, _, id, trust, dir) = try await connect(level: .full, macPermission: {
            try await MacScreenAvailability.requestRecording(granted: { permission.granted },
                request: { permission.requests += 1; return permission.granted }, progress: MacScreenAvailability.progress)
        })
        defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
        await host.receive(id, text: #"{"t":"sims.watch","rid":"denied","id":"mac:1","maxWidth":1600,"quality":70,"video":["h264"]}"#)
        try await waitFor { await wire.rows("sims.state").contains { $0["state"].string == "ended" } }
        let states = await wire.rows("sims.state")
        #expect(states.contains { $0["state"].string == "opening" && $0["note"].string == "Waiting for permission on the Mac." })
        #expect(states.last?["state"].string == "ended")
        #expect(states.last?["note"].string == "Screen Recording is off on the Mac.")
        #expect(await wire.rows("sims.video").isEmpty)
        // An earlier refusal: the next open asks macOS again and ends the same way, never left waiting.
        await host.receive(id, text: #"{"t":"sims.watch","rid":"again","id":"mac:1","maxWidth":1600,"quality":70,"video":["h264"]}"#)
        try await waitFor { await wire.rows("sims.state").filter { $0["state"].string == "ended" }.count == 2 }
        #expect(permission.requests == 2)
        // Allowed in System Settings: the next open goes live.
        permission.granted = true
        await host.receive(id, text: #"{"t":"sims.watch","rid":"allowed","id":"mac:1","maxWidth":1600,"quality":70,"video":["h264"]}"#)
        try await waitFor { await !wire.rows("sims.video").isEmpty }
    }

    @Test func aMissingDisplayIdentityCanRecoverThroughTheMainDisplay() async throws {
        let (host, installation, wire, engine, id, trust, dir) = try await connect(level: .full)
        defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
        let missing = "mac:9B20D968-C375-4C3E-8A44-39359C44254A"
        await host.receive(id, text: "{\"t\":\"sims.watch\",\"rid\":\"recover\",\"id\":\"\(missing)\",\"maxWidth\":1600,\"quality\":70,\"fps\":20,\"video\":[\"h264\"]}")
        try await waitFor {
            let videos = await wire.rows("sims.video"), errors = await wire.rows("error")
            return !videos.isEmpty || !errors.isEmpty
        }
        let errors = await wire.rows("error")
        #expect(errors.isEmpty, "\(errors)")
        #expect(await wire.rows("sims.video").contains { $0["id"].string == missing })
        await host.receive(id, text: "{\"t\":\"sims.input\",\"rid\":\"move\",\"id\":\"\(missing)\",\"do\":\"click\",\"button\":\"left\"}")
        try await waitFor { await engine.inputs.count == 1 }
        #expect(await engine.inputIDs == [missing])
        await host.receive(id, text: "{\"t\":\"sims.unwatch\",\"id\":\"\(missing)\"}")
        try await waitFor { await engine.streamsStopped == 1 }
    }

    @Test func thisMacStreamsVideoAndOnlyFullControlDrives() async throws {
        let (host, installation, wire, engine, id, trust, dir) = try await connect(level: .full)
        defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
        await host.receive(id, text: #"{"t":"sims.watch","rid":"w1","id":"mac:1","maxWidth":1600,"quality":70,"fps":20,"video":["h264"]}"#)
        try await waitFor { await wire.rows("sims.video").contains { $0["key"].bool == true } }
        #expect(await wire.rows("sims.frame").isEmpty, "no JPEG pictures any more")
        // The Mac's card is told who watches.
        try await waitFor { await engine.macViewers.last?.first?.phone == "Asad's iPhone" }
        // Full control: a right click, a scroll and a shortcut reach the Mac.
        await host.receive(id, text: #"{"t":"sims.input","rid":"i1","id":"mac:1","do":"tap","x":0.5,"y":0.5,"right":true}"#)
        await host.receive(id, text: #"{"t":"sims.input","rid":"i2","id":"mac:1","do":"scroll","x":0.5,"y":0.5,"dx":0,"dy":-0.2}"#)
        await host.receive(id, text: #"{"t":"sims.input","rid":"i3","id":"mac:1","do":"key","key":"c","mods":["command"]}"#)
        try await waitFor { await engine.inputs.count == 3 }
        #expect(await engine.inputs == [.secondaryTap(x: 0.5, y: 0.5), .scroll(x: 0.5, y: 0.5, dx: 0, dy: -0.2), .shortcut("c", modifiers: ["command"])])
        #expect(await engine.inputIDs.allSatisfy { $0 == "mac:1" })
        try await waitFor { await engine.macViewers.last?.first?.controlling == true }
        // Stop on the Mac: the phone is told, the card empties.
        await installation.devices.stopMac()
        try await waitFor { await wire.rows("sims.state").contains { $0["id"].string == "mac:1" && $0["state"].string == "ended" } }
        #expect(await engine.macViewers.last?.isEmpty == true)
    }

    /// Reviewer, 31 Oct: the safe default is that a Look-only phone may not watch this Mac's screen, nor take a still
    /// of it (`macWatchLevels`, one switch); it may still watch a simulator.
    @Test func lookOnlyPhoneMayNotWatchThisMac() async throws {
        let (host, installation, wire, _, id, trust, dir) = try await connect(level: .look)
        defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
        await host.receive(id, text: #"{"t":"sims.watch","rid":"w1","id":"mac:1","maxWidth":800,"quality":50,"video":["h264"]}"#)
        await host.receive(id, text: #"{"t":"sims.shot","rid":"s1","id":"mac:1"}"#)
        try await waitFor { await wire.rows("error").filter { ["w1", "s1"].contains($0["rid"].string ?? "") }.count == 2 }
        #expect(await wire.rows("error").allSatisfy { $0["message"].string == BackendPhoneDevices.macWatchRefused })
        let frames = await wire.rows("sims.video"), shots = await wire.rows("sims.shot")
        #expect(frames.isEmpty && shots.isEmpty)
        #expect(!BackendPhoneDevices.macWatchLevels.contains(.look))
    }

    @Test func workPhoneMayWatchThisMacButNotClick() async throws {
        let (host, installation, wire, engine, id, trust, dir) = try await connect(level: .work)
        defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
        await host.receive(id, text: #"{"t":"sims.watch","rid":"w1","id":"mac:1","maxWidth":800,"quality":50,"video":["h264"]}"#)
        try await waitFor { await !wire.rows("sims.video").isEmpty }
        await host.receive(id, text: #"{"t":"sims.input","rid":"i1","id":"mac:1","do":"tap","x":0.5,"y":0.5}"#)
        try await waitFor { await wire.rows("error").contains { $0["rid"].string == "i1" } }
        #expect(await wire.rows("error").first { $0["rid"].string == "i1" }?["message"].string == BackendPhoneDevices.macControlRefused)
        #expect(await engine.inputs.isEmpty)
    }

    /// 25 Dec: lowering a phone's access ends the view of this Mac it has open; a level that still allows it keeps it.
    @Test func loweringAPhonesAccessEndsItsOpenViewOfThisMac() async throws {
        let (host, installation, wire, engine, id, trust, dir) = try await connect(level: .full)
        defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
        let device = try #require(await trust.listDevices().first?.id)
        await host.receive(id, text: #"{"t":"sims.watch","rid":"w1","id":"mac:1","maxWidth":800,"quality":50,"video":["h264"]}"#)
        try await waitFor { await !wire.rows("sims.video").isEmpty }
        try await trust.setPhoneAccess(device, level: .work)
        await host.phoneAccessChanged(device)
        #expect(await wire.rows("sims.state").allSatisfy { $0["state"].string != "ended" }, "Work may watch")
        try await trust.setPhoneAccess(device, level: .hoot)
        await host.phoneAccessChanged(device)
        #expect(await wire.rows("sims.state").last?["state"].string == "ended")
        #expect(await wire.rows("sims.state").last?["note"].string == BackendPhoneDevices.macWatchRefused)
        #expect(await engine.streamsStopped == 1)
        #expect(await engine.macViewers.last?.isEmpty == true)
    }

    @Test func relayRetriesSoonAndNeverWaitsMoreThanThirtySeconds() {
        #expect((1...7).map { BackendRemoteRelayClient.retryDelay(attempt: $0, jitter: 1) } == [1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000])
        #expect(BackendRemoteRelayClient.retryDelay(attempt: 40, jitter: 1.2) == 30_000)
        #expect(BackendRemoteRelayClient.retryDelay(attempt: 2, jitter: 0.8) == 1_600)
        #expect(BackendRemoteRelayClient.heartbeatSeconds == 10 && BackendRemoteRelayClient.pongSeconds == 30)
    }

    /// 3 Nov (m5-direct-only, §11.7): the screen goes on the direct link as H.264, or not at all — no pictures, no relay.
    @Test func aWatchWithoutTheLinkOrVideoIsRefusedAndAnUnencodableScreenEnds() async throws {
        do {
            let (host, installation, wire, _, id, trust, dir) = try await connect(level: .full, linked: false)
            defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
            await host.receive(id, text: #"{"t":"sims.watch","rid":"w1","id":"\#(Self.iphone)","maxWidth":390,"quality":60,"video":["h264"]}"#)
            try await waitFor { await wire.rows("error").contains { $0["rid"].string == "w1" } }
            #expect(await wire.rows("error").first { $0["rid"].string == "w1" }?["message"].string == BackendPhoneDevices.needsLink)
            let video = await wire.rows("sims.video"), pictures = await wire.rows("sims.frame")
            #expect(video.isEmpty && pictures.isEmpty)
        }
        do {
            let (host, installation, wire, _, id, trust, dir) = try await connect(level: .full)
            defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
            await host.receive(id, text: #"{"t":"sims.watch","rid":"w2","id":"\#(Self.iphone)","maxWidth":390,"quality":60}"#)
            try await waitFor { await wire.rows("error").contains { $0["rid"].string == "w2" } }
            #expect(await wire.rows("error").first { $0["rid"].string == "w2" }?["message"].string == BackendPhoneDevices.needsLink, "no video asked: no pictures instead")
        }
        do {
            let (host, installation, wire, _, id, trust, dir) = try await connect(level: .full, encodes: false)
            defer { Task { await installation.stop(); await host.stop(); await trust.close(); try? FileManager.default.removeItem(at: dir) } }
            await host.receive(id, text: #"{"t":"sims.watch","rid":"w3","id":"\#(Self.iphone)","maxWidth":390,"quality":60,"video":["h264"]}"#)
            try await waitFor { await wire.rows("sims.state").contains { $0["state"].string == "ended" } }
            #expect(await wire.rows("sims.state").first { $0["state"].string == "ended" }?["note"].string == BackendPhoneDevices.cannotShow)
        }
    }

    @Test func shapesAreChecked() {
        func refused(_ text: String) -> Bool { if case .refused = BackendRemoteProtocol.parseClientMessage(text) { return true }; return false }
        #expect(refused(#"{"t":"sims.watch","id":"ios:x y","maxWidth":300,"quality":50}"#), "an id with a space")
        #expect(refused(#"{"t":"sims.input","id":"ios:abc","do":"explode"}"#))
        #expect(refused(#"{"t":"sims.input","id":"ios:abc","do":"button","button":"selfdestruct"}"#))
        #expect(refused(#"{"t":"sims.annotate","rid":"a","id":"ios:abc","shot":"zz","to":"hoot","marks":[]}"#))
        #expect(!refused(#"{"t":"sims.input","id":"android:emulator-5554","do":"swipe","x":0,"y":1,"x2":3,"y2":-1,"ms":200}"#))
        #expect(!refused(#"{"t":"sims.input","id":"mac:69733382","do":"key","key":"tab","mods":["command","shift"]}"#))
        #expect(refused(#"{"t":"sims.input","id":"mac:1","do":"key","key":"c","mods":["hyper"]}"#), "an unknown modifier")
        #expect(refused(#"{"t":"sims.input","id":"mac:1","do":"key","key":"C;rm"}"#))
        // Exactly what the Windows app sends (ComputerVideoPipeline.Watch): no `quality`.
        #expect(!refused(#"{"t":"sims.watch","id":"mac:1","rid":"computers-watch","maxWidth":2560,"fps":60,"cursor":true,"video":["h264"]}"#))
        if case .message(let message) = BackendRemoteProtocol.parseClientMessage(#"{"t":"sims.watch","id":"avd:My.Pixel_8","maxWidth":9000,"quality":5}"#) {
            #expect(message["maxWidth"].number == 2560 && message["quality"].number == 10)
        } else { Issue.record("a watch with out-of-range numbers is clamped, not refused") }
    }

    @Test func encodeKeepsUnderTheBudget() throws {
        let frame = try #require(BackendPhoneDevices.encode(Self.picture(shade: 1, width: 1290, height: 2796), maxWidth: 720, quality: 90, maxBytes: 20_000))
        #expect(frame.width <= 720 && frame.jpeg.count <= 20_000)
    }

    private func waitFor(_ predicate: @escaping @Sendable () async -> Bool) async throws {
        for _ in 0..<400 { if await predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw NativeRPCError(code: "fixture-timeout", message: "The host did not answer.")
    }
}
