import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 26 Dec 2026: devices.tree and devices.find were refused three times on a simulator started for the first time ("did not
/// say which app is in front"). Its home screen had read its accessibility setting (off) when it started; Terminal Deck
/// wrote the setting and never told the home screen. Now it posts iOS's own notice too, before every kind of question.
@Suite("Simulator screen text: the home screen is told")
struct DeviceScreenTextWakeTests {
    private static let udid = "361E6768-8A92-48D9-AE6E-0485AC142CD2"
    private func driver(_ simulator: FakeHomeScreen) -> BackendAppDeviceOwnIOS {
        .init(id: "ios:" + Self.udid, platform: .init(environment: [:], home: "/fixture", executor: simulator),
              engine: .init(helper: "/fixture/helper", dataFolder: "/fixture/data"))
    }

    @Test func theTreeOfAHomeScreenThatHadItOffIsRead() async throws {
        let simulator = FakeHomeScreen()
        let answer = try await driver(simulator).tree(scope: "visible")
        #expect(answer["foreground"]["app"].string == "com.apple.springboard")
        #expect(answer["tree"]["root"]["children"].elements?.count == 2)
        #expect(await simulator.steps == ["written", "told", "tree"])
    }

    @Test func aPointAndTheAppInFrontNeedNoTreeFirst() async throws {
        let one = FakeHomeScreen()
        #expect(try await driver(one).foreground()["app"].string == "com.apple.springboard")
        #expect(await one.steps == ["written", "told", "front"])
        let two = FakeHomeScreen()
        #expect(try await driver(two).elementAt(x: 0.5, y: 0.5)?["label"].string == "Wallet")
        #expect(await two.steps == ["written", "told", "point"])
    }

    @Test func itIsToldOnceAndAgainOnlyWhenNothingIsNamed() async throws {
        let simulator = FakeHomeScreen(), driver = driver(simulator)
        _ = try await driver.foreground(); _ = try await driver.foreground()
        #expect(await simulator.steps == ["written", "told", "front", "front"])
        await simulator.erase()
        #expect(try await driver.foreground()["app"].string == "com.apple.springboard")
        #expect(await simulator.steps.suffix(4) == ["front", "written", "told", "front"])
    }

    private func refusal(_ ask: () async throws -> Void) async -> String {
        do { try await ask(); return "" } catch { return error.localizedDescription }
    }

    @Test func oneThatNeverAnswersSaysSoForEveryQuestion() async throws {
        let simulator = FakeHomeScreen(dead: true), driver = driver(simulator)
        #expect(await refusal { _ = try await driver.tree(scope: "visible") } == FakeHomeScreen.silent)
        #expect(await refusal { _ = try await driver.foreground() } == FakeHomeScreen.silent)
        #expect(await refusal { _ = try await driver.elementAt(x: 0.5, y: 0.5) } == FakeHomeScreen.silent)
        #expect(await simulator.steps.contains("runner") == false)
    }
}

/// A simulator as measured: its home screen names nothing until the setting is written AND it is told.
private actor FakeHomeScreen: BackendAppSessionCommandExecuting {
    static let silent = "This simulator does not say what is on its screen."
    private let dead: Bool
    private var written = false, told = false
    private(set) var steps: [String] = []
    init(dead: Bool = false) { self.dead = dead }
    func erase() { written = false; told = false }

    func run(_ command: String, arguments: [String], environment: [String: String], cwd: String, timeoutMilliseconds: Int, maximumBytes: Int) -> BackendAppSessionCommandResult {
        if arguments.contains("ApplicationAccessibilityEnabled") { written = true; steps.append("written"); return .init(exitCode: 0) }
        if arguments.contains("notifyutil") {
            told = written && arguments.last == "com.apple.accessibility.cache.ax"; steps.append("told"); return .init(exitCode: 0)
        }
        guard arguments.first == "--sim-ax", arguments.count > 2 else { steps.append("runner"); return .init(stderr: "unexpected", exitCode: 1) }
        steps.append(arguments[2])
        guard told, !dead else { return .init(stdout: #"{"error":""# + Self.silent + #""}"#, exitCode: 3) }
        let app = #""app":{"pid":7,"name":"SpringBoard","bundleId":"com.apple.springboard"}"#
        let frame = #""frame":{"normalized":{"x":0,"y":0,"width":1,"height":1}}"#
        func button(_ ref: String, _ label: String) -> String { #"{"ref":"\#(ref)","role":"AXButton","label":"\#(label)",\#(frame)}"# }
        switch arguments[2] {
        case "front": return .init(stdout: "{\(app)}", exitCode: 0)
        case "point": return .init(stdout: #"{"element":\#(button("e1", "Wallet")),\#(app)}"#, exitCode: 0)
        default:
            let root = #"{"ref":"e1","role":"AXApplication",\#(frame),"children":[\#(button("e2", "Wallet")),\#(button("e3", "Siri"))]}"#
            return .init(stdout: #"{"source":"ios-accessibility","capturedAt":"2026-12-26T13:00:00Z","root":\#(root),\#(app),"stats":{"nodeCount":3,"truncated":false,"quality":"full"}}"#, exitCode: 0)
        }
    }
    func detach(_ command: String, arguments: [String], environment: [String: String], cwd: String) {}
}
