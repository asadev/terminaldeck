import Foundation
import TerminalDeckNativeCore
import XCTest
@testable import TerminalDeckBackend

/// 26 Dec 2026: an agent that works from far away tests an app on a simulator or emulator without a session on the
/// Mac: several steps in one call, waiting for the screen, the app's log and crash, the phone's settings, and a phone of
/// its own. No device is touched here: the service and the commands are stand-ins.
final class DeviceAppTestingToolsTests: XCTestCase {
    private typealias V = NativeRPCValue
    private typealias R = BackendDeckToolsMachinesDeviceRules
    private let phone = "ios:AE0835B7-3AC6-467D-AB49-EF48CE064D22", droid = "android:emulator-5554"
    private let agent = BackendDeckToolsMachinesPortContext(.key, key: "k1")
    private func object(_ fields: [String: V]) -> V { BackendDeckToolsMachinesPortObject(fields) }
    private func step(_ kind: String, _ fields: [String: V] = [:]) -> V { object(fields).setting("do", .string(kind)) }
    private func steps(_ rows: [V], _ more: [String: V] = [:]) -> V { object(more).setting("deviceId", .string(phone)).setting("steps", .array(rows)) }

    // MARK: devices_steps

    func testStepsAreDoneInOrderAndEachIsSaid() async throws {
        let device = TestedPhone()
        let area = BackendDeckToolsMachinesDevices(service: device)
        let answer = try await area.run("devices.steps", steps([step("tap", ["name": .string("Pay")]), step("type", ["text": .string("hunter2-secret")]),
                                                                step("swipe", ["direction": .string("up")]), step("button", ["button": .string("home")])]), agent).value
        XCTAssertEqual(answer["ok"].bool, true); XCTAssertEqual(answer["done"].number, 4); XCTAssertEqual(answer["of"].number, 4)
        let did = await device.did.filter { $0 != "tree" && $0 != "open" }
        XCTAssertEqual(did, ["tap", "type", "swipe", "button"])
        let words = await device.said
        XCTAssertEqual(words, ["tapped “Pay”", "typed 14 characters", "swiped up", "pressed home"], "each step is one line on Screens")
        XCTAssertFalse(answer["steps"].compact.contains("hunter2"))
        XCTAssertGreaterThan(answer["elements"].elements?.count ?? 0, 0, "the last screen is in the answer")
    }
    func testNothingIsDoneWhenALaterStepIsWrong() async throws {
        let device = TestedPhone(), area = BackendDeckToolsMachinesDevices(service: device)
        do { _ = try await area.run("devices.steps", steps([step("tap", ["name": .string("Pay")]), step("wait_for")]), agent); XCTFail("a wait without a name") }
        catch { XCTAssertTrue(R.words(error).hasPrefix("Step 2: ") && R.words(error).hasSuffix("Nothing was done."), R.words(error)) }
        let did = await device.did
        XCTAssertEqual(did, [])
        XCTAssertThrowsError(try R.steps(steps(Array(repeating: step("tap", ["name": .string("Pay")]), count: 26))))
        XCTAssertThrowsError(try R.steps(steps([])))
    }
    func testStepsStopAtTheFirstThatFailsAndSayTheCrash() async throws {
        let device = TestedPhone(crash: object(["app": .string("ae.island.app"), "reason": .string("Fatal error: no card")]))
        let area = BackendDeckToolsMachinesDevices(service: device)
        let answer = try await area.run("devices.steps", steps([step("tap", ["name": .string("Pay")]), step("tap", ["name": .string("Nowhere")]), step("button", ["button": .string("home")])],
                                                               ["answer": .string("none")]), agent).value
        XCTAssertEqual(answer["ok"].bool, false); XCTAssertEqual(answer["done"].number, 1)
        XCTAssertEqual(answer["failed"]["step"].number, 2); XCTAssertEqual(answer["failed"]["do"].string, "tap")
        XCTAssertEqual(answer["crashed"]["app"].string, "ae.island.app")
        XCTAssertTrue(answer["elements"].isNullish, "answer none leaves the screen out")
        let did = await device.did
        XCTAssertFalse(did.contains("button"))
    }
    func testAWaitReadsTheScreenAgainWhenThePictureChanged() async throws {
        let device = TestedPhone(), area = BackendDeckToolsMachinesDevices(service: device)
        await device.appears("Welcome", after: 0.4)
        let answer = try await area.run("devices.steps", steps([step("wait_for", ["name": .string("Welcome"), "seconds": .number(20)])], ["answer": .string("none")]), agent).value
        XCTAssertEqual(answer["ok"].bool, true)
        let reads = await device.did.filter { $0 == "tree" }.count
        XCTAssertLessThanOrEqual(reads, 4, "read when the picture changed, not by the clock")
    }
    func testFindWaitsUntilItIsThereOrSaysItWasNot() async throws {
        let device = TestedPhone(), area = BackendDeckToolsMachinesDevices(service: device)
        await device.appears("Welcome", after: 0.3)
        let there = try await area.run("devices.find", object(["deviceId": .string(phone), "name": .string("Welcome"), "waitFor": .string("appears"), "seconds": .number(20)]), agent).value
        XCTAssertEqual(there["met"].bool, true); XCTAssertEqual(there["count"].number, 1)
        let still = try await area.run("devices.find", object(["deviceId": .string(phone), "name": .string("Pay"), "waitFor": .string("goes"), "seconds": .number(0.5)]), agent).value
        XCTAssertEqual(still["met"].bool, false)
    }
    func testStepsCountOneByOneAndNothingTypedIsLogged() {
        let args = steps([step("type", ["text": .string("hunter2")]), step("tap", ["x": .number(0.5), "y": .number(0.5)])])
        XCTAssertEqual(R.allowance("devices.steps", args), 2); XCTAssertEqual(R.allowance("devices.tap", args), 1)
        XCTAssertFalse(R.logged("devices.steps", args).compact.contains("hunter2"))
        let set = R.logged("devices.set", object(["clipboard": .string("hunter2"), "push": object(["body": .string("hunter2")]), "appearance": .string("dark")]))
        XCTAssertFalse(set.compact.contains("hunter2")); XCTAssertEqual(set["appearance"].string, "dark")
        XCTAssertFalse(R.logged("devices.open_app", object(["arguments": .array([.string("-token=hunter2")])])).compact.contains("hunter2"))
    }

    func testAValueOfAnotherShapeIsNeverLogged() {
        // A client that sends its lists as text: the call is refused, and the log says only that something was there.
        let steps = R.logged("devices.steps", object(["deviceId": .string(phone), "steps": .string(#"[{"do":"type","text":"hunter2"}]"#)]))
        XCTAssertEqual(steps["steps"].string, "[steps]"); XCTAssertEqual(steps["deviceId"].string, phone)
        XCTAssertFalse(R.logged("devices.steps", self.steps([.string("type hunter2"), step("type", ["text": .array([.string("hunter2")])])])).compact.contains("hunter2"))
        XCTAssertEqual(R.logged("devices.open_app", object(["arguments": .string("-token=hunter2")]))["arguments"].string, "[arguments]")
        XCTAssertEqual(R.logged("devices.type", object(["text": .array([.string("hunter2")])]))["text"].string, "[text]")
        XCTAssertEqual(R.logged("devices.set", object(["clipboard": object(["text": .string("hunter2")])]))["clipboard"].string, "[clipboard]")
        XCTAssertTrue(R.logged("devices.open_app", object(["app": .string("a.b")]))["arguments"].isNullish)
    }
    func testAPhoneThatHangsNeverHoldsTheCallPastItsTime() async throws {
        let device = TestedPhone(hangs: true), area = BackendDeckToolsMachinesDevices(service: device)
        let started = Date()
        let answer = try await area.steps(steps([step("wait_for", ["name": .string("Welcome"), "seconds": .number(60)]), step("button", ["button": .string("home")])]), agent, total: 3).value
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(answer["ok"].bool, false); XCTAssertEqual(answer["failed"]["step"].number, 1)
        XCTAssertFalse(answer["screenProblem"].isNullish, "the last screen could not be read, and the answer says so")
        let again = Date()
        do { _ = try await area.find(phone, try XCTUnwrap(R.selector(object(["name": .string("Welcome")]))), gone: false, object(["seconds": .number(60)]), total: 2); XCTFail("the screen was never read") }
        catch { XCTAssertTrue(error is BackendAppDeviceDeadline.Expired, R.words(error)) }
        XCTAssertLessThan(Date().timeIntervalSince(again), 4)
    }

    // MARK: Gestures

    func testDoubleTapDragAndPinchGoTheirOwnWay() async throws {
        let device = TestedPhone(), area = BackendDeckToolsMachinesDevices(service: device)
        let twice = try await area.run("devices.tap", object(["deviceId": .string(phone), "x": .number(0.5), "y": .number(0.4), "count": .number(2)]), agent).value
        XCTAssertEqual(twice["doubleTap"].bool, true)
        _ = try await area.run("devices.swipe", object(["deviceId": .string(phone), "from": object(["x": .number(0.5), "y": .number(0.3)]), "to": object(["x": .number(0.5), "y": .number(0.7)]), "holdMs": .number(600)]), agent)
        let pinched = try await area.run("devices.swipe", object(["deviceId": .string(phone), "pinch": .string("out")]), agent).value
        XCTAssertEqual(pinched["pinched"].string, "out")
        let gestures = await device.gestures
        XCTAssertEqual(gestures.first, .doubleTap(x: 0.5, y: 0.4)); XCTAssertEqual(gestures.last, .pinch(x: 0.5, y: 0.5, apart: true, ms: 500))
        guard gestures.count == 3, case .drag(_, let fromY, _, let toY, let hold, _) = gestures[1] else { return XCTFail("hold and drag") }
        XCTAssertEqual(hold, 600); XCTAssertEqual(fromY, 0.3); XCTAssertEqual(toY, 0.7)
        XCTAssertThrowsError(try R.taps(object(["count": .number(3)]))); XCTAssertThrowsError(try R.taps(object(["count": .number(2), "holdMs": .number(500)])))
        XCTAssertThrowsError(try R.gesture(object(["pinch": .string("in"), "direction": .string("up")])))
    }
    func testEveryGestureStaysOnTheScreenAndLiftsItsFingers() {
        let all: [BackendAppDeviceGesture] = [.doubleTap(x: 1, y: 0), .drag(fromX: 0, fromY: 0, toX: 1, toY: 1, holdMs: 500, ms: 300),
                                              .pinch(x: 0.5, y: 0.02, apart: true, ms: 400), .pinch(x: 0.5, y: 0.5, apart: false, ms: 400)]
        for gesture in all {
            let steps = gesture.steps
            XCTAssertEqual(steps.last?.up, true); XCTAssertEqual(steps.map(\.atMs), steps.map(\.atMs).sorted())
            for finger in steps.flatMap(\.fingers) { XCTAssertTrue((0...1).contains(finger.x) && (0...1).contains(finger.y)) }
        }
        let out = BackendAppDeviceGesture.pinch(x: 0.5, y: 0.5, apart: true, ms: 400).steps
        func reach(_ step: BackendAppDeviceTouchStep?) -> Double { abs((step?.fingers.last?.y ?? 0) - (step?.fingers.first?.y ?? 0)) }
        XCTAssertGreaterThan(reach(out.last), reach(out.first))
    }

    // MARK: devices_open_app without a session

    private func openApp(_ device: TestedPhone, _ args: [String: V], _ context: BackendDeckToolsMachinesContext) async throws -> BackendMCPToolReply {
        let attachments = BackendUIGSessionSimulatorAttachments(resolveLocalSession: { .init(sessionID: $0, incarnation: "first") })
        let tool = try XCTUnwrap(BackendANDROIDPhoneOpenApp(service: device, attachments: attachments)
            .definitions(environment: BackendDeckToolsMachinesPortEnvironment(context)).first)
        return try await tool.handler(BackendDeckToolsMachinesPortNativeContext(), object(args))
    }
    func testAnAgentOpensAnAppWithoutASession() async throws {
        let device = TestedPhone()
        let reply = try await openApp(device, ["platform": .string("ios"), "app": .string("ae.island.app"), "arguments": .array([.string("-demo")]), "restart": .bool(true)], agent)
        XCTAssertFalse(reply.isError, reply.content.compactMap { $0["text"].string }.joined())
        XCTAssertEqual(reply.structuredContent?["deviceId"].string, phone)
        XCTAssertEqual(reply.structuredContent?["done"].elements?.first?.string, "shown on the page Screens")
        let orders = await device.orders
        XCTAssertEqual(orders, [.init(app: "ae.island.app", arguments: ["-demo"], restart: true)])
        let said = await device.said
        XCTAssertEqual(said.first, "took it")
    }
    func testItNeverTakesAPhoneSomebodyElseUses() async throws {
        let session = BackendAppDeviceUser(kind: .session, name: "", sessionID: "s9")
        let busy = TestedPhone(users: [phone: session])
        let refused = try await openApp(busy, ["platform": .string("ios"), "app": .string("ae.island.app")], agent)
        XCTAssertTrue(refused.isError)
        XCTAssertTrue(refused.content.compactMap { $0["text"].string }.joined().contains("is in use"))
        let his = TestedPhone(his: [phone])
        let left = try await openApp(his, ["platform": .string("ios")], agent)
        XCTAssertTrue(left.isError, "the phone he has open himself is his")
        // Named, it is used all the same: whoever asks for it by its id means it.
        let named = try await openApp(busy, ["platform": .string("ios"), "deviceId": .string(phone)], agent)
        XCTAssertFalse(named.isError)
    }
    func testASessionStillGetsThePhoneThatIsRunning() async throws {
        let session = BackendDeckToolsMachinesPortContext(.session, session: "s1")
        let other = BackendAppDeviceUser(kind: .session, name: "", sessionID: "s9")
        for device in [TestedPhone(his: [phone]), TestedPhone(users: [phone: other])] {
            let reply = try await openApp(device, ["platform": .string("ios")], session)
            XCTAssertFalse(reply.isError, reply.content.compactMap { $0["text"].string }.joined())
            XCTAssertEqual(reply.structuredContent?["deviceId"].string, phone)
        }
    }
    func testWhoHasAPhone() {
        let me = BackendAppDeviceUser(kind: .agent, name: "Claude"), other = BackendAppDeviceUser(kind: .agent, name: "Duet")
        let rows = ["ios:a", "ios:b", "ios:c", "ios:d", "ios:e"].map { object(["id": .string($0)]) }
        let taken = BackendANDROIDPhoneOpenApp.taken(rows: rows, me: me, session: nil, users: ["ios:a": me, "ios:b": other], attached: ["ios:c": ["s1"]], his: ["ios:a", "ios:d"])
        XCTAssertEqual(Set(taken.keys), ["ios:b", "ios:c", "ios:d"]); XCTAssertEqual(taken["ios:b"], "Duet uses it")
        XCTAssertNil(BackendANDROIDPhoneOpenApp.taken(rows: rows, me: .init(kind: .session, name: "", sessionID: "s1"), session: "s1", users: [:], attached: ["ios:c": ["s1"]], his: ["ios:c"])["ios:c"])
    }
    /// What an agent says it uses a phone for never makes it somebody else, and holds for its next steps.
    func testTheSameAgentStaysTheSameWhateverItWorksOn() async {
        let me = BackendAppDeviceUser(kind: .agent, name: "Claude"); var labelled = me; labelled.label = "Shop"
        XCTAssertTrue(me.isSame(labelled)); XCTAssertFalse(me.isSame(.init(kind: .agent, name: "Duet"))); XCTAssertFalse(me.isSame(nil))
        let rows = [object(["id": .string(phone)])]
        XCTAssertTrue(BackendANDROIDPhoneOpenApp.taken(rows: rows, me: me, session: nil, users: [phone: labelled], attached: [:], his: [phone]).isEmpty)
        let manager = BackendAppDeviceManager(locate: { .unavailable("fixture") }, platform: .init(environment: [:], home: "/fixture"), picturesDirectory: { URL(fileURLWithPath: "/fixture") })
        await manager.used(phone, by: labelled, .init("opened it")); await manager.used(phone, by: me, .init("tapped"))
        let users = await manager.users(); XCTAssertEqual(users[phone]?.label, "Shop")
    }
    func testWhatIsAboutOneAppNeedsItsName() {
        for key in ["restart", "uninstall", "reset"] { XCTAssertThrowsError(try BackendANDROIDPhoneOpenApp.order(object([key: .bool(true)])), key) }
        XCTAssertNoThrow(try BackendANDROIDPhoneOpenApp.order(object(["reset": .bool(true), "installPath": .string("/b/App.app")])))
        XCTAssertTrue(try BackendANDROIDPhoneOpenApp.order(object(["platform": .string("ios")])).isEmpty)
    }

    // MARK: The commands

    func testALinkStaysWholeInThePhonesShell() async throws {
        let bench = try CommandBench(); defer { bench.finish() }
        try await bench.apps(droid).open("https://a.example/x?one=1&two=2")
        let command = try XCTUnwrap(bench.commands.last)
        XCTAssertEqual(command.last, "'https://a.example/x?one=1&two=2'"); XCTAssertTrue(command.contains("android.intent.action.VIEW"))
        XCTAssertEqual(BackendAppDeviceApps.quoted("it's"), "'it'\\''s'")
    }
    func testAFailedInstallSaysTheRealReason() async throws {
        let bench = try CommandBench { command in
            command.contains("install") ? .init(stdout: "Performing Streamed Install\nFailure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: signatures do not match]", exitCode: 0) : .init(exitCode: 0)
        }
        defer { bench.finish() }
        let build = bench.folder.appendingPathComponent("app.apk"); try Data([1]).write(to: build)
        do { try await bench.apps(droid).install(build.path); XCTFail("adb said Failure") }
        catch { XCTAssertTrue(R.words(error).contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE"), R.words(error)) }
        do { try await bench.apps(droid).install("/nowhere/app.apk"); XCTFail("no such file") } catch { XCTAssertTrue(R.words(error).contains("There is no app.apk")) }
    }
    func testAnAppIsStartedAgainWithItsArguments() async throws {
        let bench = try CommandBench(); defer { bench.finish() }
        let done = try await bench.apps(phone).carry(out: .init(app: "ae.island.app", arguments: ["-demo", "YES"]))
        XCTAssertEqual(done.elements?.first?.string, "closed and opened ae.island.app again")
        XCTAssertEqual(bench.commands.last, ["simctl", "launch", "--terminate-running-process", String(phone.dropFirst(4)), "ae.island.app", "-demo", "YES"])
        XCTAssertEqual(try BackendAppDeviceApps.extras(["mode=demo one"]), ["--es", "'mode'", "'demo one'"])
        XCTAssertThrowsError(try BackendAppDeviceApps.extras(["-demo"]))
        XCTAssertThrowsError(try BackendAppDeviceApps.identifier("x; rm"))
    }
    func testSettingsSayWhatWasDoneAndWhatThePhoneCannot() async throws {
        let bench = try CommandBench(); defer { bench.finish() }
        var change = BackendAppDeviceSettings.Change()
        change.app = "ae.island.app"; change.appearance = "dark"; change.permissions = [.init(name: "photos", access: "allow"), .init(name: "camera", access: "allow")]
        let answer = try await bench.settings(phone).apply(change)
        XCTAssertEqual(answer["done"].elements?.compactMap(\.string), ["photos for ae.island.app: allow", "dark"])
        XCTAssertEqual(answer["notDone"].elements?.first?["what"].string, "permission camera")
        XCTAssertTrue(bench.commands.contains(["simctl", "privacy", String(phone.dropFirst(4)), "grant", "photos", "ae.island.app"]))
        var push = BackendAppDeviceSettings.Change(); push.app = "ae.island.app"; push.push = object(["title": .string("Hi")])
        do { _ = try await bench.settings(droid).apply(push); XCTFail("Android has no test message") } catch { XCTAssertTrue(R.words(error).hasPrefix("Nothing was changed.")) }
        XCTAssertThrowsError(try R.change(object([:]))); XCTAssertThrowsError(try R.change(object(["location": object(["latitude": .number(200), "longitude": .number(0)])])))
        let payload = try NativeRPCValue.parseJSON(BackendAppDeviceSettings.payload(object(["title": .string("Hi"), "badge": .number(3)])))
        XCTAssertEqual(payload["aps"]["alert"]["title"].string, "Hi"); XCTAssertEqual(payload["aps"]["badge"].number, 3)
        XCTAssertThrowsError(try BackendAppDeviceSettings.payload(object([:])))
    }
    /// 31 Dec: a session is never offered devices_shutdown, so no answer sends it there.
    func testTheWordsNameOnlyWhatASessionHas() async throws {
        let bench = try CommandBench(); defer { bench.finish() }
        var change = BackendAppDeviceSettings.Change(); change.language = "ar"
        let done = try await bench.settings(phone).apply(change)["done"].compact
        XCTAssertTrue(done.contains("xcrun simctl shutdown \(phone.dropFirst(4))"), done)
        XCTAssertFalse(done.contains("devices_shutdown"), done)
        let open = try BackendDeckToolsMachinesPortSpec("devices.open").description
        XCTAssertTrue(open.contains("xcrun simctl shutdown"), open); XCTAssertFalse(open.contains("devices.shutdown"), open)
    }
    func testAPhotoOutsideAKeysFoldersIsNotRead() {
        XCTAssertTrue(BackendDeckToolsMachinesDevices.mayRead("/Users/someone/Pictures/a.png", agent), "a key without a folder limit")
        XCTAssertFalse(BackendDeckToolsMachinesDevices.mayRead("/Users/someone/Pictures/a.png", BackendDeckToolsMachinesPortContext(.remote)))
    }

    // MARK: Logs and crashes

    func testTheNewestLinesThatFit() {
        let text = "Timestamp  Ty Process\n" + (1...10).map { "line \($0)" }.joined(separator: "\n")
        XCTAssertEqual(BackendAppDeviceLog.last(text, contains: nil, lines: 3).lines, ["line 8", "line 9", "line 10"])
        XCTAssertEqual(BackendAppDeviceLog.last(text, contains: "LINE 1", lines: 5).lines, ["line 1", "line 10"])
        XCTAssertEqual(BackendAppDeviceLog.last("", contains: nil, lines: 5).lines, [])
        let secret = "sk-ant-" + "api03-" + String(repeating: "Ab1", count: 30)
        XCTAssertFalse(BackendAppDeviceLog.last("key \(secret)", contains: nil, lines: 5).lines.joined().contains(secret))
    }
    func testTheAppsOwnWordsAreNotAFailedReading() async throws {
        let log = "12-26 18:00:00.000 E/Pay ( 1234): Exception occurred while loading profile\nError: x"
        let crash = """
        1798290000.123  1234  1250 E AndroidRuntime: FATAL EXCEPTION: main
        1798290000.123  1234  1250 E AndroidRuntime: Process: ae.island.app, PID: 1234
        1798290000.123  1234  1250 E AndroidRuntime: java.lang.IllegalStateException: Exception occurred
        Error: x
        """
        let bench = try CommandBench { command in
            if command.contains("pidof") { return .init(stdout: "1234\n", exitCode: 0) }
            if command.contains("date") { return .init(stdout: "1798290000\n", exitCode: 0) }
            return .init(stdout: command.contains("crash") ? crash : log, exitCode: 0)
        }
        defer { bench.finish() }
        for id in [droid, phone] {
            let answer = try await bench.log(id).lines(.init(app: "ae.island.app"))
            XCTAssertEqual(answer["lines"].elements?.count, 2, id); XCTAssertEqual(answer["lines"].elements?.last?.string, "Error: x")
        }
        let found = try await bench.log(droid).crash(app: "ae.island.app", since: nil)
        XCTAssertEqual(found["app"].string, "ae.island.app"); XCTAssertEqual(found["reason"].string?.contains("Exception occurred"), true)
        // What says how it went is still read for its words.
        XCTAssertThrowsError(try BackendAppDeviceApps.answered(.init(stdout: "Exception occurred while executing 'grant'", exitCode: 0), "No."))
    }
    func testAnAndroidCrashIsItsReasonAndTopOfTheStack() {
        let text = """
        --------- beginning of crash
        1798290000.123  1234  1250 E AndroidRuntime: FATAL EXCEPTION: main
        1798290000.123  1234  1250 E AndroidRuntime: Process: ae.island.app, PID: 1234
        1798290000.123  1234  1250 E AndroidRuntime: java.lang.IllegalStateException: no card
        1798290000.123  1234  1250 E AndroidRuntime: \tat ae.island.app.Pay.open(Pay.kt:12)
        """
        let crash = BackendAppDeviceLog.androidCrash(text, app: "ae.island.app", since: nil)
        XCTAssertEqual(crash["app"].string, "ae.island.app"); XCTAssertEqual(crash["reason"].string, "java.lang.IllegalStateException: no card")
        XCTAssertEqual(crash["stack"].elements?.first?.string, "at ae.island.app.Pay.open(Pay.kt:12)")
        XCTAssertTrue(BackendAppDeviceLog.androidCrash(text, app: "other.app", since: nil).isNullish)
        XCTAssertTrue(BackendAppDeviceLog.androidCrash(text, app: nil, since: Date(timeIntervalSince1970: 1_798_290_100)).isNullish)
    }
    func testASimulatorCrashIsOfItsOwnPhoneOnly() {
        let udid = String(phone.dropFirst(4))
        let report = """
        {"app_name":"Island"}
        {"procPath":"/Users/x/Library/Developer/CoreSimulator/Devices/\(udid)/data/Containers/Bundle/Application/A/Island.app/Island","procName":"Island",
        "bundleInfo":{"CFBundleIdentifier":"ae.island.app"},"exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},"asi":{"libswiftCore.dylib":["Island/Pay.swift:12: Fatal error: no card"]},
        "faultingThread":0,"threads":[{"frames":[{"imageIndex":0,"symbol":"Pay.open()","sourceFile":"Pay.swift","sourceLine":12}]}],"usedImages":[{"name":"Island"}]}
        """
        let crash = BackendAppDeviceLog.simulatorReport(report, udid: udid, app: "ae.island.app", at: Date())
        XCTAssertEqual(crash?["reason"].string?.hasPrefix("Island/Pay.swift:12: Fatal error: no card"), true)
        XCTAssertEqual(crash?["stack"].elements?.first?.string, "Island  Pay.open()  Pay.swift:12")
        XCTAssertNil(BackendAppDeviceLog.simulatorReport(report, udid: UUID().uuidString, app: nil, at: Date()))
        XCTAssertNil(BackendAppDeviceLog.simulatorReport(report, udid: udid, app: "other.app", at: Date()))
    }

    // MARK: A fresh simulator

    func testAFreshSimulatorIsTheNewestUnlessItIsNamed() throws {
        func system(_ version: String, _ models: [String]) -> V {
            object(["name": .string("iOS " + version), "version": .string(version), "identifier": .string("rt-" + version), "isAvailable": .bool(true),
                    "supportedDeviceTypes": .array(models.map { object(["name": .string($0), "identifier": .string("dt-" + $0)]) })])
        }
        let json = object(["runtimes": .array([system("26.4", ["iPhone 17", "iPad Air"]), system("27.3", ["iPad Pro", "iPhone 18 Pro", "iPhone 17"])])])
        XCTAssertEqual(try BackendAppDeviceCreate.choose(json, model: nil, system: nil), .init(model: "iPhone 18 Pro", modelID: "dt-iPhone 18 Pro", system: "iOS 27.3", systemID: "rt-27.3"))
        XCTAssertEqual(try BackendAppDeviceCreate.choose(json, model: "iphone 17", system: "iOS 26").systemID, "rt-26.4")
        XCTAssertThrowsError(try BackendAppDeviceCreate.choose(json, model: "iPhone 4", system: nil)); XCTAssertThrowsError(try BackendAppDeviceCreate.choose(json, model: nil, system: "9"))
        XCTAssertEqual(BackendAppDeviceCreate.name("Claude", "iPhone 18 Pro", among: ["Claude iPhone 18 Pro"]), "Claude iPhone 18 Pro 2")
    }
    func testCreateIsForAnAgentAndNotForASession() async throws {
        let device = TestedPhone(), area = BackendDeckToolsMachinesDevices(service: device)
        let made = try await area.run("devices.open", object(["create": .bool(true)]), agent).value
        XCTAssertEqual(made["id"].string, phone); XCTAssertEqual(made["created"]["name"].string, "fresh")
        let session = BackendDeckToolsMachinesPortContext(.session, session: "s1")
        do { _ = try await area.policy(BackendDeckToolsMachinesPortSpec("devices.open"), object(["create": .bool(true)]), session); XCTFail("a session uses the phones that are there") } catch {}
    }
}

/// One simulator that is on, with the checkout screen of the other device tests; a word can appear on it later.
private actor TestedPhone: BackendDeckToolsMachinesDeviceService {
    typealias V = NativeRPCValue
    static let id = "ios:AE0835B7-3AC6-467D-AB49-EF48CE064D22"
    private let base = BackendDeckToolsMachinesPortDevices()
    private(set) var did: [String] = [], said: [String] = []
    private(set) var orders: [BackendAppDeviceApps.Order] = [], gestures: [BackendAppDeviceGesture] = []
    private let crash: V, others: [String: BackendAppDeviceUser], his: Set<String>, hangs: Bool
    private var changed: AsyncStream<Void>.Continuation?
    init(crash: V = .null, users: [String: BackendAppDeviceUser] = [:], his: Set<String> = [], hangs: Bool = false) { self.crash = crash; others = users; self.his = his; self.hangs = hangs }

    func appears(_ words: String, after seconds: Double) {
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            var root = BackendDeckToolsMachinesPortDevices.checkout()
            root.children.append(DeviceNode(ref: "r20", role: "AXStaticText", label: words, frame: .init(x: 0.1, y: 0.3, width: 0.5, height: 0.05)))
            await base.setRoot(root)
            changed?.yield()
        }
    }
    func pictures(_ id: String) -> AsyncStream<Void>? { let (stream, found) = AsyncStream.makeStream(of: Void.self); changed = found; return stream }
    func users() -> [String: BackendAppDeviceUser] { others }
    func hisDevices() -> Set<String> { his }
    func more(_ id: String, _ request: BackendAppDeviceRequest) throws -> V {
        switch request {
        case .gesture(let gesture): gestures.append(gesture); return .null
        case .app(let order): orders.append(order); return .array([.string("opened \(order.app ?? "")")])
        case .crash: return crash
        default: return .null
        }
    }
    func create(_ order: BackendAppDeviceCreate.Order) -> V { BackendDeckToolsMachinesPortObject(["id": .string(Self.id), "name": .string("fresh")]) }
    func used(_ id: String, by user: BackendAppDeviceUser, _ step: BackendAppDeviceStep) { said.append(step.words) }
    func unavailable() -> String? { nil }
    func list() -> [V] { [BackendDeckToolsMachinesPortDevices.entry(BackendDeckToolsMachinesPortObject(["id": .string(Self.id)]))] }
    func boot(_ id: String) -> V { did.append("boot"); return BackendDeckToolsMachinesPortObject(["ok": .bool(true), "id": .string(id)]) }
    func shutDown(_ id: String) async -> V { await base.shutDown(id) }
    func open(_ id: String) async -> V { did.append("open"); return await base.open(id) }
    func screenshot(_ id: String) async -> V { await base.screenshot(id) }
    func tap(_ id: String, x: Double, y: Double, holdMS: Int?) { did.append("tap") }
    func swipe(_ id: String, from: V, to: V, durationMS: Int) { did.append("swipe") }
    func type(_ id: String, text: String) { did.append("type") }
    func key(_ id: String, key: String, modifiers: [String]) { did.append("key") }
    func button(_ id: String, button: String) { did.append("button") }
    func rotate(_ id: String, to: String) -> String { to }
    func tree(_ id: String, scope: String) async -> BackendDeckToolsMachinesDeviceTreeAnswer {
        did.append("tree")
        if hangs { try? await Task.sleep(for: .seconds(60)) }
        return await base.tree(id, scope: scope)
    }
    func rounds() -> [V] { [] }
}

/// Notes every command instead of running it.
private final class CommandBench: BackendAppSessionCommandExecuting, @unchecked Sendable {
    typealias Answer = @Sendable ([String]) -> BackendAppSessionCommandResult
    let folder: URL
    private let answer: Answer
    private let lock = NSLock()
    private var seen: [[String]] = []
    var commands: [[String]] { lock.withLock { seen } }
    init(_ answer: @escaping Answer = { _ in .init(exitCode: 0) }) throws {
        self.answer = answer
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("td-command-bench-" + UUID().uuidString + ".noindex", isDirectory: true)
        let tools = folder.appendingPathComponent("sdk/platform-tools", isDirectory: true)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let adb = tools.appendingPathComponent("adb"); try Data("#!/bin/sh\n".utf8).write(to: adb)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: adb.path)
    }
    func finish() { try? FileManager.default.removeItem(at: folder) }
    private var platform: BackendAppDevicePlatform {
        .init(environment: ["ANDROID_HOME": folder.appendingPathComponent("sdk").path], home: folder.path, executor: self)
    }
    func apps(_ id: String) -> BackendAppDeviceApps { .init(platform: platform, id: id) }
    func log(_ id: String) -> BackendAppDeviceLog { .init(platform: platform, id: id) }
    func settings(_ id: String) -> BackendAppDeviceSettings { .init(platform: platform, id: id) }
    func run(_ command: String, arguments: [String], environment: [String: String], cwd: String,
             timeoutMilliseconds: Int, maximumBytes: Int) async -> BackendAppSessionCommandResult {
        lock.withLock { seen.append(arguments) }
        return answer(arguments)
    }
    func detach(_ command: String, arguments: [String], environment: [String: String], cwd: String) async throws {}
}
