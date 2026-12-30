import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Screens page (26 Dec): who used a device and how, said by the device tools for every caller, and never the typed text.
final class BackendAppDeviceUseTests: XCTestCase, @unchecked Sendable {
    private let phone = "ios:AAAA-1111"
    private func object(_ row: [String: NativeRPCValue]) -> NativeRPCValue { BackendDeckToolsMachinesPortObject(row) }
    private func words(_ tool: String, _ args: [String: NativeRPCValue], _ answer: [String: NativeRPCValue] = [:]) -> String? {
        BackendAppDeviceStep.of(tool, object(["deviceId": .string(phone)].merging(args) { $1 }), answer: object(answer))?.step.words
    }

    func testWhoIsTheKeysNameHootOrTheSession() {
        func context(_ kind: BackendDeckToolsMachinesContext.Kind, session: String? = nil, machine: String = "", keyName: String? = nil) -> BackendDeckToolsMachinesContext {
            .init(kind: kind, attended: true, sessionID: session, machineID: machine, keyID: "k", keyName: keyName, rpc: .init(caller: .nativeApp, ownerID: "fixture"),
                  startedByCopilot: { _ in false }, noteStarted: { _ in })
        }
        XCTAssertEqual(BackendAppDeviceUser.of(context(.key, keyName: "Claude")), .init(kind: .agent, name: "Claude"))
        XCTAssertEqual(BackendAppDeviceUser.of(context(.key)).name, "An AI app")
        XCTAssertEqual(BackendAppDeviceUser.of(context(.local)), .init(kind: .hoot, name: "Hoot"))
        XCTAssertEqual(BackendAppDeviceUser.of(context(.session, session: "s1")), .init(kind: .session, name: "", sessionID: "s1"))
        XCTAssertEqual(BackendAppDeviceUser.of(context(.session, session: "hoot")).kind, .hoot)
        XCTAssertEqual(BackendAppDeviceUser.of(context(.session, session: "s1", machine: "other")).kind, .other)
        XCTAssertEqual(BackendAppDeviceUser.of(context(.remote)).kind, .other)
    }

    func testStepsArePlainWords() {
        XCTAssertEqual(words("devices.open", [:]), "opened it")
        XCTAssertEqual(words("devices.open", [:], ["started": .bool(true)]), "started it")
        XCTAssertEqual(words("devices.screenshot", [:]), "took a picture")
        XCTAssertEqual(words("devices.tree", [:]), "read the screen")
        XCTAssertEqual(words("devices.find", [:]), "read the screen")
        XCTAssertEqual(words("devices.swipe", ["direction": .string("up")]), "swiped up")
        XCTAssertEqual(words("devices.swipe", [:]), "swiped")
        XCTAssertEqual(words("devices.button", ["button": .string("home")]), "pressed home")
        XCTAssertEqual(words("devices.button", ["rotate": .string("left")]), "turned it")
        XCTAssertNil(words("devices.list", [:]))
        XCTAssertNil(words("devices.shutdown", [:]))
        XCTAssertNil(BackendAppDeviceStep.of("devices.tap", object(["deviceId": .string("mac:screen")]), answer: object([:])), "the Mac's own screen is not on the page")
        XCTAssertEqual(BackendAppDeviceStep.opened(app: "settings", installPath: nil, url: nil).words, "opened Settings")
        XCTAssertEqual(BackendAppDeviceStep.opened(app: "a.b.c", installPath: "/x/Shop.app", url: nil).words, "opened Shop")
        XCTAssertEqual(BackendAppDeviceStep.opened(app: nil, installPath: nil, url: "https://a.example/?token=1").words, "opened a link")
    }

    func testTheTypedTextIsNeverInAStep() {
        let secret = "hunter2-parola"
        XCTAssertEqual(words("devices.type", ["text": .string(secret)]), "typed 14 characters")
        XCTAssertEqual(words("devices.type", ["text": .string("a")]), "typed 1 character")
        XCTAssertEqual(words("devices.type", ["text": .string(secret), "key": .string("return")]), "typed 14 characters and pressed return")
        XCTAssertEqual(words("devices.type", ["key": .string(secret)]), "pressed a key")
        XCTAssertEqual(words("devices.button", ["button": .string(secret)]), "pressed a button")
        // On Android a field's name can be its content.
        XCTAssertEqual(words("devices.tap", [:], ["element": object(["role": .string("edit text"), "name": .string(secret)])]), "tapped a text field")
        XCTAssertEqual(words("devices.tap", [:], ["element": object(["role": .string("button"), "name": .string(secret), "secret": .bool(true)])]), "tapped a text field")
    }

    func testAKeyThatWasTappedIsNeverNamed() {
        func tapped(_ role: String, _ name: String) -> String? {
            words("devices.tap", [:], ["element": object(["role": .string(role), "name": .string(name)])])
        }
        XCTAssertEqual(tapped("key", "p"), "tapped a key")
        XCTAssertEqual(tapped("key", "shift"), "tapped a key")
        XCTAssertEqual(tapped("AXKey", "space"), "tapped a key")
        XCTAssertEqual(tapped("keyboard", "qwerty"), "tapped a key")
        XCTAssertEqual(tapped("button", "1"), "tapped a key")
        XCTAssertEqual(tapped("button", " 1 "), "tapped a key")
        XCTAssertEqual(tapped("button", "OK"), "tapped “OK”")
    }

    func testATapCarriesItsNameAndPlace() throws {
        let answer = object(["tapped": object(["x": .number(0.5), "y": .number(1.4)]), "element": object(["role": .string("button"), "name": .string("Sign in")])])
        let done = try XCTUnwrap(BackendAppDeviceStep.of("devices.tap", object(["deviceId": .string(phone)]), answer: answer))
        XCTAssertEqual(done.id, phone)
        XCTAssertEqual(done.step, .init("tapped “Sign in”", from: .init(x: 0.5, y: 1)))
        XCTAssertEqual(words("devices.tap", [:], ["longPress": .bool(true)]), "held the screen")
    }

    func testEveryCallIsSaidOnceAfterItWorked() async throws {
        let log = UsedDevices()
        let area = BackendDeckToolsMachinesDevices(service: log)
        _ = try await area.run("devices.type", object(["deviceId": .string(phone), "text": .string("hello")]), BackendDeckToolsMachinesPortContext(.session, session: "s1"))
        var rows = await log.rows
        XCTAssertEqual(rows.map(\.id), [phone]); XCTAssertEqual(rows.map(\.words), ["typed 5 characters"]); XCTAssertEqual(rows.first?.user.sessionID, "s1")
        do { _ = try await area.run("devices.tap", object(["deviceId": .string(phone), "ref": .string("r999")]), BackendDeckToolsMachinesPortContext()); XCTFail("no such element") } catch {}
        rows = await log.rows
        XCTAssertEqual(rows.count, 1, "a call that failed did nothing on the phone")
    }

    func testTheMessagesToTheWindow() {
        XCTAssertEqual(BackendAppDeviceNews.changed.push.channel, "devices:changed"); XCTAssertTrue(BackendAppDeviceNews.changed.push.arguments.isEmpty)
        let used = BackendAppDeviceNews.used(id: phone, by: .init(kind: .session, name: "", sessionID: "s1"), step: .init("swiped up", from: .init(x: 0.5, y: 0.8), to: .init(x: 0.5, y: 0.2)), at: Date(timeIntervalSince1970: 2)).push
        XCTAssertEqual(used.channel, "devices:used"); XCTAssertEqual(used.arguments.first?.string, phone)
        let row = used.arguments[1]
        XCTAssertEqual(row["who"].string, "session"); XCTAssertEqual(row["sessionId"].string, "s1"); XCTAssertEqual(row["words"].string, "swiped up")
        XCTAssertEqual(row["at"].number, 2_000); XCTAssertEqual(row["from"]["y"].number, 0.8); XCTAssertEqual(row["to"]["y"].number, 0.2)
        XCTAssertEqual(BackendAppDeviceNews.ended(id: phone).push.arguments, [.string(phone), .null])
        XCTAssertTrue(BackendCompositionDevices.events.isSuperset(of: ["devices:changed", "devices:used"]), "the window may be told")
    }
}

/// The device service, noting who used what.
private actor UsedDevices: BackendDeckToolsMachinesDeviceService {
    struct Row { let id: String; let user: BackendAppDeviceUser; let words: String }
    typealias V = NativeRPCValue
    private let base = BackendDeckToolsMachinesPortDevices()
    private(set) var rows: [Row] = []
    func used(_ id: String, by user: BackendAppDeviceUser, _ step: BackendAppDeviceStep) { rows.append(.init(id: id, user: user, words: step.words)) }
    func unavailable() async -> String? { await base.unavailable() }
    func list() async throws -> [V] { await base.list() }
    func boot(_ id: String) async throws -> V { await base.boot(id) }
    func shutDown(_ id: String) async throws -> V { await base.shutDown(id) }
    func open(_ id: String) async throws -> V { await base.open(id) }
    func screenshot(_ id: String) async throws -> V { await base.screenshot(id) }
    func tap(_ id: String, x: Double, y: Double, holdMS: Int?) async throws { await base.tap(id, x: x, y: y, holdMS: holdMS) }
    func swipe(_ id: String, from: V, to: V, durationMS: Int) async throws { await base.swipe(id, from: from, to: to, durationMS: durationMS) }
    func type(_ id: String, text: String) async throws { await base.type(id, text: text) }
    func key(_ id: String, key: String, modifiers: [String]) async throws { await base.key(id, key: key, modifiers: modifiers) }
    func button(_ id: String, button: String) async throws { await base.button(id, button: button) }
    func rotate(_ id: String, to: String) async throws -> String { await base.rotate(id, to: to) }
    func tree(_ id: String, scope: String) async throws -> BackendDeckToolsMachinesDeviceTreeAnswer { await base.tree(id, scope: scope) }
    func rounds() async throws -> [V] { await base.rounds() }
}
