import Foundation
import TerminalDeckNativeCore
import XCTest
@testable import TerminalDeckBackend

/// A TextEdit window: a button and its words, a field with its label, a password, a drawing area, and the menus.
private actor MacAppWindowsFake: BackendMacAppWindowService {
    var calls: [String] = []
    static let root = DeviceNode(ref: "w", role: "AXWindow", label: "Letter", frame: .init(x: 0, y: 0, width: 1, height: 1), children: [
        DeviceNode(ref: "e1", role: "AXButton", label: "Send…", placeholder: "Send", enabled: true, frame: .init(x: 0.8, y: 0.9, width: 0.1, height: 0.05), children: [
            DeviceNode(ref: "e2", role: "AXStaticText", text: "Send…", frame: .init(x: 0.8, y: 0.9, width: 0.1, height: 0.05))]),
        DeviceNode(ref: "e3", role: "AXStaticText", text: "Name", frame: .init(x: 0.1, y: 0.1, width: 0.1, height: 0.05)),
        DeviceNode(ref: "e4", role: "AXTextField", label: "Name", value: String(repeating: "Dear reader. ", count: 40), frame: .init(x: 0.3, y: 0.1, width: 0.4, height: 0.05)),
        secret,
        DeviceNode(ref: "e6", role: "AXButton", label: "Twice", frame: .init(x: 0.1, y: 0.5, width: 0.1, height: 0.05)),
        DeviceNode(ref: "e7", role: "AXButton", label: "Twice", frame: .init(x: 0.6, y: 0.5, width: 0.1, height: 0.05)),
        DeviceNode(ref: "e8", role: "AXButton", label: "Below", frame: .init(x: 0.1, y: 1.8, width: 0.1, height: 0.05))])
    static var secret: DeviceNode {
        var node = DeviceNode(ref: "e5", role: "AXSecureTextField", label: "Password", frame: .init(x: 0.3, y: 0.2, width: 0.4, height: 0.05))
        node.valueRedacted = true; return node
    }
    static let menus = DeviceNode(ref: "menus", role: "AXMenuBar", children: [
        DeviceNode(ref: "m1", role: "AXMenuBarItem", label: "File", children: [
            BackendMacAppRules.menuNode(ref: "m2", path: ["File", "Save"], enabled: true, checked: false),
            BackendMacAppRules.menuNode(ref: "m3", path: ["File", "Save As…"], enabled: true, checked: false),
            BackendMacAppRules.menuNode(ref: "m4", path: ["File", "Close"], enabled: true, checked: false)]),
        DeviceNode(ref: "m5", role: "AXMenuBarItem", label: "Window", children: [BackendMacAppRules.menuNode(ref: "m6", path: ["Window", "Close"], enabled: true, checked: true)])])
    static let reading = BackendMacAppReading(app: "TextEdit", title: "Letter", root: root, menus: menus, truncated: false)

    func list() -> [NativeRPCValue] { [.object([.init("id", .string("mac:window:77")), .init("name", .string("TextEdit · Letter")), .init("app", .string("TextEdit"))])] }
    func appName(_ window: UInt32) -> String? { window == 77 ? "TextEdit" : nil }
    func read(_ window: UInt32, everything: Bool, menus: Bool) -> BackendMacAppReading { Self.reading }
    func tap(_ window: UInt32, element: BackendMacAppRules.Selector, hold: Bool) throws -> BackendMacAppDone {
        let node = try BackendMacAppRules.resolve(Self.reading, element); calls.append("tap " + node.ref)
        if node.valueRedacted { throw NativeRPCError(code: "not-permitted", message: BackendMacAppRules.forHim("TextEdit · Letter", "a password field")) }
        return .init(app: "TextEdit", title: "Letter", way: .quiet, element: node)
    }
    func tap(_ window: UInt32, x: Double, y: Double, hold: Bool) -> BackendMacAppDone { calls.append("tap at"); return .init(app: "TextEdit", title: "Letter", way: .pointer) }
    func type(_ window: UInt32, text: String?, key: String?, modifiers: [String]) -> BackendMacAppDone {
        calls.append("type"); var field = Self.root.children[2]; field.label = nil; field.value = text
        if text == "abc" { // a field that makes capitals
            field.value = "ABC"
            return .init(app: "TextEdit", title: "Letter", way: .quiet, element: field, note: BackendMacAppRules.unsure(.changed, reads: "ABC", key: key), unsure: true)
        }
        return .init(app: "TextEdit", title: "Letter", way: .quiet, element: field)
    }
    func press(_ window: UInt32, button: String) -> BackendMacAppDone { calls.append("button " + button); return .init(app: "TextEdit", title: "Letter", way: .quiet) }
    func scroll(_ window: UInt32, direction: String) -> BackendMacAppDone { calls.append("scroll " + direction); return .init(app: "TextEdit", title: "Letter", way: .quiet) }
    func open(_ app: String) -> (name: String, windows: [NativeRPCValue]) { calls.append("open " + app); return ("TextEdit", list()) }
}

final class BackendMacAppWindowsTests: XCTestCase {
    typealias V = NativeRPCValue
    typealias Rules = BackendMacAppRules
    private let fake = MacAppWindowsFake()
    private func object(_ fields: [String: V]) -> V { BackendDeckToolsMachinesPortObject(fields) }
    private func context(_ kind: BackendDeckToolsMachinesContext.Kind, stands: Bool = false, session: String? = nil) -> BackendDeckToolsMachinesContext {
        .init(kind: kind, attended: true, sessionID: session, keyID: kind == .key ? "k" : nil, standsInForHoot: stands, rpc: .init(caller: .nativeApp, ownerID: "fixture"),
              startedByCopilot: { _ in false }, noteStarted: { _ in })
    }
    private func pictures() -> BackendDeckToolsMacPictures {
        .init(authorize: { _ in true }, displays: { [BackendDeckToolsMachinesPortObject(["id": .string("mac:main"), "usable": .bool(true)])] },
              screenshot: { BackendDeckToolsMachinesPortObject(["path": .string("/fixture/" + $0 + ".png")]) }, appWindows: .init(service: fake))
    }
    private func call(_ tool: String, _ args: V, _ context: BackendDeckToolsMachinesContext, _ environment: BackendDeckToolsMachinesPortEnvironment? = nil) async throws -> BackendMCPToolReply {
        let attachments = BackendUIGSessionSimulatorAttachments(resolveLocalSession: { .init(sessionID: $0, incarnation: "one") })
        let service = BackendDeckToolsMachinesPortDevices(), environment = environment ?? .init(context)
        let definitions = try BackendUIGSessionSimulatorMCP(service: service, attachments: attachments, macPictures: pictures()).definitions(environment: environment)
            + BackendANDROIDPhoneOpenApp(service: service, attachments: attachments, macPictures: pictures()).definitions(environment: environment)
        return try await XCTUnwrap(definitions.first { $0.spec.id == tool }).handler(BackendDeckToolsMachinesPortNativeContext(), args)
    }
    private func window(_ fields: [String: V] = [:]) -> V { object(fields.merging(["deviceId": .string("mac:window:77")]) { a, _ in a }) }
    private func words(_ reply: BackendMCPToolReply) -> String { reply.content.compactMap { $0["text"].string }.joined() }

    func testIds() {
        XCTAssertEqual(BackendMacAppTarget.parse("mac:window:77"), .window(77))
        XCTAssertEqual(BackendMacAppTarget.parse("mac:app:com.apple.TextEdit"), .app("com.apple.TextEdit"))
        XCTAssertEqual(BackendMacAppTarget.parse("mac:app:TextEdit")?.id, "mac:app:TextEdit")
        for other in ["mac:app", "mac:main", "mac:app:", "mac:window:", "mac:window:0", "mac:window:7a", "mac:window:99999999999", "mac:app:../x", "ios:AAAA-1111", "", nil] {
            XCTAssertNil(BackendMacAppTarget.parse(other), other ?? "nil")
        }
    }

    func testOnlyHootAndAKeyThatStandsInForHootSeeAndUseAppWindows() async throws {
        for caller in [context(.local), context(.key, stands: true)] {
            let list = try await call("devices.list", object([:]), caller)
            XCTAssertTrue(list.structuredContent?["devices"].elements?.contains { $0["id"].string == "mac:window:77" } == true)
            XCTAssertTrue(list.structuredContent?["note"].string?.contains("mac:window:") == true)
            let shot = try await call("devices.screenshot", window(), caller)
            XCTAssertEqual(shot.structuredContent?["path"].string, "/fixture/mac:window:77.png")
        }
        // A display too, for the key that stands in for Hoot.
        let display = try await call("devices.screenshot", object(["deviceId": .string("mac:main")]), context(.key, stands: true))
        XCTAssertFalse(display.isError)
        let before = await fake.calls.count
        for caller in [context(.key), context(.session, session: "s1"), context(.remote), context(.remote, stands: true)] {
            let list = try await call("devices.list", object([:]), caller)
            XCTAssertFalse(list.structuredContent?["devices"].elements?.contains { $0["id"].string == "mac:window:77" } == true, "\(caller.kind)")
            for (tool, args) in [("devices.screenshot", window()), ("devices.tree", window()), ("devices.find", window(["name": .string("Name")])), ("devices.tap", window(["name": .string("Send")])),
                                 ("devices.type", window(["text": .string("x")])), ("devices.button", window(["button": .string("close")])), ("devices.swipe", window(["direction": .string("up")])),
                                 ("devices.open", object(["deviceId": .string("mac:app:com.apple.TextEdit")])),
                                 ("devices.open_app", object(["platform": .string("mac"), "app": .string("com.apple.TextEdit")]))] {
                let reply = try await call(tool, args, caller)
                XCTAssertTrue(reply.isError, "\(tool) as \(caller.kind)")
            }
        }
        let after = await fake.calls.count
        XCTAssertEqual(after, before)
    }

    func testTheMarkOfAKeyComesFromTheKeyItself() {
        XCTAssertFalse(context(.remote, stands: true).standsInForHoot)
        XCTAssertFalse(context(.session, stands: true).standsInForHoot)
        XCTAssertTrue(context(.key, stands: true).standsInForHoot)
    }

    func testStepsAnswerTheWayAndLogTheAppAndElementNeverTheText() async throws {
        let environment = BackendDeckToolsMachinesPortEnvironment(context(.key, stands: true)), caller = context(.key, stands: true)
        let tapped = try await call("devices.tap", window(["name": .string("send")]), caller, environment)
        XCTAssertEqual(tapped.structuredContent?["way"].string, "without the pointer")
        XCTAssertEqual(tapped.structuredContent?["tapped"]["name"].string, "Send…")
        let spot = try await call("devices.tap", window(["x": .number(0.5), "y": .number(0.6)]), caller, environment)
        XCTAssertEqual(spot.structuredContent?["way"].string, "with the pointer")
        let typed = try await call("devices.type", window(["text": .string("hush-hush"), "key": .string("return")]), caller, environment)
        XCTAssertEqual(typed.structuredContent?["typedCharacters"].number, 9)
        let log = await environment.log()
        XCTAssertFalse(log.contains("hush"))
        XCTAssertTrue(log.contains("Tap the element \\\"send\\\" in TextEdit") || log.contains("Tap the element"), log)
        XCTAssertTrue(log.contains("Type 9 characters and press return in TextEdit"), log)
        XCTAssertTrue(log.contains("\"macWay\":\"without the pointer\"") && log.contains("\"macWay\":\"with the pointer\""), log)
        let asked = await environment.questionCount()
        XCTAssertEqual(asked, 0)
    }

    func testWhatAMacWindowCannotDoIsSaidBeforeAnythingHappens() async throws {
        let caller = context(.local)
        let drag = try await call("devices.swipe", window(["from": object(["x": .number(0.1), "y": .number(0.1)]), "to": object(["x": .number(0.5), "y": .number(0.5)])]), caller)
        XCTAssertTrue(drag.isError && words(drag).contains("direction"))
        let home = try await call("devices.button", window(["button": .string("home")]), caller)
        XCTAssertTrue(home.isError && words(home).contains("close, minimize, zoom"))
        let off = try await call("devices.shutdown", window(), caller)
        XCTAssertTrue(off.isError)
        let shot = try await call("devices.screenshot", object(["deviceId": .string("mac:app:com.apple.TextEdit")]), caller)
        XCTAssertTrue(shot.isError && words(shot).contains("devices_open"))
        // What only a phone can do is refused, never done as something else.
        for (tool, more) in [("devices.tap", ["name": V.string("Send"), "count": .number(2)]), ("devices.swipe", ["pinch": .string("in")]), ("devices.find", ["name": .string("Send"), "waitFor": .string("appears")]),
                             ("devices.steps", ["steps": .array([object(["do": .string("tap"), "name": .string("Send")])])]), ("devices.log", [:]), ("devices.set", ["appearance": .string("dark")])] {
            let refused = try await call(tool, window(more), caller)
            XCTAssertTrue(refused.isError && words(refused).contains("not for a window of this Mac"), tool + ": " + words(refused))
        }
        let calls = await fake.calls
        XCTAssertEqual(calls, [])
        // And a phone has no window buttons.
        let phone = try await call("devices.button", object(["deviceId": .string("ios:AAAA-1111"), "button": .string("close")]), caller)
        XCTAssertTrue(phone.isError)
    }

    func testAnAppIsOpenedByEitherTool() async throws {
        let caller = context(.key, stands: true)
        for (tool, args) in [("devices.open", object(["deviceId": .string("mac:app:com.apple.TextEdit")])),
                             ("devices.open_app", object(["platform": .string("mac"), "app": .string("com.apple.TextEdit")])),
                             ("devices.open_app", object(["platform": .string("ios"), "deviceId": .string("mac:app:com.apple.TextEdit")]))] {
            let reply = try await call(tool, args, caller)
            XCTAssertEqual(reply.structuredContent?["id"].string, "mac:window:77", words(reply))
        }
        let calls = await fake.calls
        XCTAssertEqual(calls, Array(repeating: "open com.apple.TextEdit", count: 3))
        let none = try await call("devices.open_app", object(["platform": .string("mac")]), caller)
        XCTAssertTrue(none.isError)
    }

    func testTreeAndFindReadTheWindowAndItsMenus() async throws {
        let caller = context(.local)
        let tree = try await call("devices.tree", window(), caller)
        XCTAssertEqual(tree.structuredContent?["menus"], .array([.string("File"), .string("Window")]))
        XCTAssertEqual(tree.structuredContent?["elements"].elements?.first { $0["name"].string == "Password" }?["secret"].bool, true)
        let full = try await call("devices.tree", window(["scope": .string("full")]), caller)
        XCTAssertTrue(full.structuredContent?["menus"].elements?.contains(.string("File > Save As…")) == true)
        let find = try await call("devices.find", window(["name": .string("File>Save as...")]), caller)
        XCTAssertEqual(find.structuredContent?["matches"].elements?.compactMap { $0["name"].string }, ["File > Save As…"])
        let field = try await call("devices.find", window(["role": .string("text field")]), caller)
        XCTAssertEqual(field.structuredContent?["matches"].elements?.first?["valueCharacters"].number, 520) // the whole text, not its first 200 characters
    }

    func testOneNameMeansOneElement() throws {
        func ref(_ name: String?, role: String? = nil) throws -> String { try Rules.resolve(MacAppWindowsFake.reading, .init(name: name, identifier: nil, role: role, partial: false)).ref }
        XCTAssertEqual(try ref("Send…"), "e1")   // the button, not the words in it
        XCTAssertEqual(try ref("send"), "e1")
        XCTAssertEqual(try ref("Name"), "e4")    // the field, not its label
        XCTAssertEqual(try ref("Below"), "e8")   // scrolled away, still reached
        XCTAssertEqual(try ref("Save"), "m2")
        XCTAssertEqual(try ref("file › save as..."), "m3")
        XCTAssertEqual(try ref("Window > Close"), "m6")
        XCTAssertThrowsError(try ref("Close"))   // two menu items
        XCTAssertThrowsError(try ref("Twice"))
        XCTAssertThrowsError(try ref("Nowhere"))
    }

    func testWhatIsScrolledAwayIsNotUnderTheClick() {
        let area = NormRect(x: 0.1, y: 0.2, width: 0.8, height: 0.3)
        XCTAssertEqual(Rules.shown(.init(x: 0.1, y: 0.1, width: 0.8, height: 6), in: area), area)
        XCTAssertTrue(Rules.shown(.init(x: 0.1, y: 0.7, width: 0.2, height: 0.1), in: area)?.isOffScreen == true)
        XCTAssertEqual(Rules.shown(area, in: nil), area)
        let root = DeviceNode(ref: "w", role: "AXWindow", frame: .init(x: 0, y: 0, width: 1, height: 1), children: [
            DeviceNode(ref: "s", role: "AXScrollArea", frame: area, children: [DeviceNode(ref: "t", role: "AXTextArea", frame: Rules.shown(.init(x: 0.1, y: 0.1, width: 0.8, height: 6), in: area))])])
        XCTAssertNil(Rules.smallest(atX: 0.5, y: 0.8, in: root)) // the drawing area below the text says nothing: a real click there
        XCTAssertNotNil(Rules.smallest(atX: 0.5, y: 0.3, in: root))
    }

    func testNeverByAnAgent() {
        for bundle in ["com.apple.SecurityAgent", "com.apple.loginwindow", "com.apple.LocalAuthentication.UIAgent", "com.apple.LocalAuthenticationRemoteService", "com.apple.UserNotificationCenter",
                       "com.apple.coreservices.uiagent", "com.apple.accessibility.universalAccessAuthWarn", "com.apple.PassKitUIXPCService", "com.apple.tcc.AuthorizationPromptService"] {
            XCTAssertTrue(Rules.isForHim(bundleID: bundle, program: nil), bundle)
        }
        XCTAssertTrue(Rules.isForHim(bundleID: nil, program: "SecurityAgent"))
        XCTAssertFalse(Rules.isForHim(bundleID: "com.apple.TextEdit", program: "TextEdit"))
        XCTAssertFalse(Rules.isForHim(bundleID: "org.example.loginwindow", program: "loginwindow"))
        XCTAssertTrue(Rules.isSecret(role: "AXTextField", subrole: "AXSecureTextField"))
        XCTAssertFalse(Rules.isSecret(role: "AXTextField", subrole: nil))
    }

    func testPrivacySwitchesAreHisAndTheRestOfSystemSettingsIsNot() {
        XCTAssertTrue(Rules.isPrivacyPage(title: "Accessibility", chosen: "Privacy & Security", searching: false))
        XCTAssertFalse(Rules.isPrivacyPage(title: "Accessibility", chosen: "Accessibility", searching: false))
        XCTAssertFalse(Rules.isPrivacyPage(title: "Bluetooth", chosen: "Bluetooth", searching: false))
        XCTAssertTrue(Rules.isPrivacyPage(title: "Full Disk Access", chosen: nil, searching: false))
        XCTAssertTrue(Rules.isPrivacyPage(title: "Mitteilungen", chosen: "Datenschutz", searching: false, localName: "Datenschutz"))
        for searching in [true, false] {
            XCTAssertFalse(Rules.isPrivacyPage(title: "Displays", chosen: nil, searching: searching))
            XCTAssertFalse(Rules.isPrivacyPage(title: "Displays", chosen: "Displays", searching: searching))
            // Reached through the search field: the marked row is the result, not "Privacy & Security".
            XCTAssertTrue(Rules.isPrivacyPage(title: "Full Disk Access", chosen: "Full Disk Access", searching: searching))
            XCTAssertTrue(Rules.isPrivacyPage(title: "Screen & System Audio Recording", chosen: "General", searching: searching))
        }
        XCTAssertTrue(Rules.isPrivacyPage(title: "Accessibility", chosen: "Accessibility", searching: true))
        XCTAssertTrue(Rules.isPrivacyPage(title: "Accessibility", chosen: nil, searching: false))
        XCTAssertTrue(Rules.isPrivacyControl(role: "AXSwitch") && Rules.isPrivacyControl(role: "AXButton") && Rules.isPrivacyControl(role: nil))
        XCTAssertFalse(Rules.isPrivacyControl(role: "AXRow"))
    }

    func testWhichHandle() {
        XCTAssertEqual(Rules.handle(role: "AXButton", actions: ["AXShowMenu", "AXPress"], canFocus: true, canSelect: false, hold: false), .perform("AXPress"))
        XCTAssertEqual(Rules.handle(role: "AXButton", actions: ["AXShowMenu", "AXPress"], canFocus: true, canSelect: false, hold: true), .perform("AXShowMenu"))
        XCTAssertEqual(Rules.handle(role: "AXTextField", actions: ["AXConfirm"], canFocus: true, canSelect: false, hold: false), .focus)
        XCTAssertEqual(Rules.handle(role: "AXRow", actions: [], canFocus: false, canSelect: true, hold: false), .select)
        XCTAssertNil(Rules.handle(role: "AXGroup", actions: ["AXShowMenu"], canFocus: false, canSelect: false, hold: false)) // a drawing area: a real click
        XCTAssertNil(Rules.handle(role: "AXSlider", actions: ["AXIncrement", "AXPress"], canFocus: true, canSelect: false, hold: false))
        XCTAssertTrue(Rules.standsForItsParent("AXStaticText"))
        XCTAssertFalse(Rules.standsForItsParent("AXGroup"))
    }

    func testWritingWithoutKeys() {
        XCTAssertEqual(Rules.inserted("b", into: "ac", at: NSRange(location: 1, length: 0)), "abc")
        XCTAssertEqual(Rules.inserted("X", into: "a😀c", at: NSRange(location: 1, length: 2)), "aXc")
        XCTAssertEqual(Rules.inserted("!", into: "a", at: nil), "a!")
        XCTAssertEqual(Rules.inserted("!", into: "a", at: NSRange(location: 9, length: 1)), "a!")
        XCTAssertTrue(Rules.took("two\nlines", before: "", after: "two lines"))
        XCTAssertFalse(Rules.took("text", before: "text", after: "text"))
        XCTAssertFalse(Rules.took("text", before: "a", after: "b"))
        XCTAssertTrue(Rules.took("\n", before: "a", after: "a\n"))
    }

    func testTextIsNeverWrittenTwice() {
        func written(_ text: String, _ before: String, _ after: String, accepted: Bool = true) -> Rules.Written {
            Rules.written(text, before: before, after: after, expected: before + text, accepted: accepted)
        }
        XCTAssertEqual(written("abc", "", "abc"), .took)
        XCTAssertEqual(written("abc", "", "ABC"), .changed)
        XCTAssertEqual(written("1000", "", "1,000"), .changed)
        XCTAssertEqual(written("12345", "", "123"), .changed)       // a length limit
        XCTAssertEqual(written("abc", "", ""), .silent)             // a slow field: the text may still arrive
        XCTAssertEqual(written("abc", "", "", accepted: false), .untouched)
        XCTAssertEqual(written("abc", "x", "xABC", accepted: false), .changed) // refused, and yet something happened
        // The same words over the marked same words.
        XCTAssertEqual(Rules.written("same", before: "same", after: "same", expected: "same", accepted: true), .took)
        let changed = Rules.unsure(.changed, reads: "ABC", key: "return")
        XCTAssertTrue(changed.contains("“ABC”") && changed.contains("return was not pressed") && changed.contains("Check the field") && !changed.contains("again"), changed)
        let silent = Rules.unsure(.silent, reads: "", key: nil)
        XCTAssertTrue(silent.contains("is empty") && silent.contains("real keys") && !silent.contains("pressed"), silent)
    }

    func testAnUnsureWriteNeverSaysItTypedOrPressed() async throws {
        let reply = try await call("devices.type", window(["text": .string("abc"), "key": .string("return")]), context(.local))
        XCTAssertFalse(reply.isError)
        XCTAssertEqual(reply.structuredContent?["pressed"], .null)
        XCTAssertEqual(reply.structuredContent?["typedCharacters"], .null)
        XCTAssertTrue(reply.structuredContent?["note"].string?.contains("“ABC”") == true)
    }

    func testAnOldDebtNeverTakesTheFrontFromHim() {
        // The menu was left open at second 100 in app 7.
        XCTAssertTrue(Rules.stillOwed(to: 7, front: 7, madeAt: 100, now: 130, sinceHisInput: 31))
        XCTAssertFalse(Rules.stillOwed(to: 7, front: 8, madeAt: 100, now: 130, sinceHisInput: 31)) // he is in another app
        XCTAssertFalse(Rules.stillOwed(to: 7, front: nil, madeAt: 100, now: 130, sinceHisInput: 31))
        XCTAssertFalse(Rules.stillOwed(to: 7, front: 7, madeAt: 100, now: 130, sinceHisInput: 10)) // he clicked or typed since
    }

    func testAPromptOfMacOSStopsClicksUnderItAndAllKeys() {
        func layer(_ layer: Int, width: CGFloat = 300, height: CGFloat = 200, alpha: Double = 1) -> Rules.Layer { .init(number: 5, pid: 5, layer: layer, frame: .init(x: 100, y: 100, width: width, height: height), alpha: alpha) }
        let on = CGPoint(x: 150, y: 120), beside = CGPoint(x: 900, y: 900)
        for height in [0, 8, 25, 101, 2000] {
            XCTAssertNotNil(Rules.prompt(at: on, of: [layer(height)]))
            XCTAssertNil(Rules.prompt(at: beside, of: [layer(height)]))
            XCTAssertNotNil(Rules.prompt(at: nil, of: [layer(height)])) // keys and menu commands: wherever it is
        }
        XCTAssertNil(Rules.prompt(at: nil, of: [layer(8, width: 40), layer(8, height: 20), layer(8, alpha: 0)]))
        XCTAssertNil(Rules.prompt(at: nil, of: []))
    }

    func testARealClickWaitsForHisHands() {
        var clock = 0.0
        // He types until second 3, then rests.
        XCTAssertTrue(Rules.waitForPause(idle: { clock < 3 ? 0.1 : clock - 3 }, now: { clock }, sleep: { clock += $0 }))
        XCTAssertGreaterThanOrEqual(clock, 3.5); XCTAssertLessThan(clock, 3.8)
        clock = 0
        XCTAssertFalse(Rules.waitForPause(idle: { 0.1 }, now: { clock }, sleep: { clock += $0 }))
        XCTAssertGreaterThanOrEqual(clock, 20); XCTAssertLessThan(clock, 20.5)
        clock = 0
        XCTAssertFalse(Rules.waitForPause(idle: { 0.1 }, now: { clock }, sleep: { clock += $0 }, cancelled: { clock > 1 }))
        XCTAssertLessThan(clock, 2)
    }

    func testAClickNeverLandsInTheWindowOnTop() {
        func layer(_ number: UInt32, pid: Int32, layer: Int = 0, alpha: Double = 1) -> Rules.Layer { .init(number: number, pid: pid, layer: layer, frame: .init(x: 0, y: 0, width: 100, height: 100), alpha: alpha) }
        let spot = CGPoint(x: 50, y: 50)
        XCTAssertEqual(Rules.onTop(at: spot, of: [layer(9, pid: 9, layer: 25), layer(8, pid: 8, alpha: 0), layer(1, pid: 1), layer(2, pid: 2)])?.pid, 1)
        XCTAssertEqual(Rules.onTop(at: spot, of: [layer(3, pid: 3, layer: 3), layer(1, pid: 1)])?.pid, 3)
        XCTAssertNil(Rules.onTop(at: CGPoint(x: 500, y: 5), of: [layer(1, pid: 1)]))
    }
}
