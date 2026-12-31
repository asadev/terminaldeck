import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// The allowances as the app connects them (26 Dec: 82 taps of his connected agent were refused in one day).
final class CommandLimitsTests: XCTestCase {
    private func definition(_ id: String, tier: BackendMCPTier = .act) throws -> BackendDeckToolsDefinition {
        let spec = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"), description: "Fixture.",
            inputSchema: .object([.init("type", .string("object"))]), tier: tier)
        return .init(spec: spec, title: "Fixture") { _, _ in .value(.object([.init("ok", .bool(true))])) }
    }
    private func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CommandLimitsTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
    private func control(_ policies: [BackendDeckCoreSecurityToolPolicy], in directory: URL) throws -> BackendDeckCoreSecurityControl {
        // The minute's total (240) is not what is measured here.
        try .init(log: .init(directory: directory.appendingPathComponent("actions")), consent: .init(ask: { _ in false }), policies: policies,
            budgets: .init(all: .init(limit: 10_000, windowMilliseconds: 60_000)), checkArguments: { _, _ in })
    }

    /// The function that builds every tool's rule in the app, not a rule a test wrote.
    @MainActor
    func testTheAppsOwnRuleSpendsTheDeviceAllowanceForTapsAndCommands() async throws {
        let directory = try directory()
        let store = try NativeStateStore(file: directory.appendingPathComponent("data/state.json"), ownership: .readOnly)
        let data = try XCTUnwrap(store.file).deletingLastPathComponent().standardizedFileURL
        let root = try BackendCompositionRoot(dataRoot: data, state: store, environment: [:], home: directory.path)
        let state = await BackendCompositionState.make(store: store, settings: root.settings, dataRoot: data,
            registry: root.registry, copilotRoot: { _ in directory.appendingPathComponent("copilot").path })
        let configuration = try BackendAccountConfiguration(dataDirectory: data, homeDirectory: directory, appName: "Terminal Deck Fixture",
            appID: "terminaldeck", helperExecutable: directory.appendingPathComponent("never-run-helper"), inheritedEnvironment: root.preparedSessions.environment)
        addTeardownBlock { await state.stop(); try await root.shutdown() }
        let joins = BackendCompositionProductionBindings(root: root, state: state, configuration: configuration)
        let small = ["devices.tap", "devices.swipe", "devices.type", "devices.button", "devices.steps", "devices.set", "devices.open_app", "devices.record", "commands.run"]
        for id in small { XCTAssertTrue(joins.nativePolicy(try definition(id)).spendsDeviceInput, id) }
        for id in ["devices.erase", "sessions.rename", "browser.open"] { XCTAssertFalse(joins.nativePolicy(try definition(id)).spendsDeviceInput, id) }

        let control = try control([joins.nativePolicy(try definition("devices.tap")), joins.nativePolicy(try definition("sessions.rename"))], in: directory)
        // What the call itself then answers does not matter here, only whether the allowance let it through.
        let agent = BackendDeckCoreSecurityCaller(kind: .session, tiers: [.read, .act, .alter], sessionID: "s1", machineID: "")
        for number in 1...300 {
            let tap = await control.call(name: "devices_tap", arguments: .object([]), options: .init(caller: agent))
            XCTAssertNotEqual(tap.refusal, .rateLimited, "tap \(number)")
        }
        let over = await control.call(name: "devices_tap", arguments: .object([]), options: .init(caller: agent)); XCTAssertEqual(over.refusal, .rateLimited)
        for _ in 1...30 {
            let change = await control.call(name: "sessions_rename", arguments: .object([]), options: .init(caller: agent)); XCTAssertNotEqual(change.refusal, .rateLimited)
        }
        let changes = await control.call(name: "sessions_rename", arguments: .object([]), options: .init(caller: agent)); XCTAssertEqual(changes.refusal, .rateLimited)
    }

    func testHootAndTheKeyThatStandsInForItMayChangeThreeHundredTimes() async throws {
        let tool = try definition("sessions.rename").spec
        let control = try control([.init(tool: tool, summary: { _, _ in "Rename" }, run: { _, _ in .init(value: .bool(true)) })], in: try directory())
        func key(_ door: Bool) -> BackendDeckCoreSecurityCaller {
            .init(kind: .key, tiers: [.read, .act, .alter], keyID: door ? "door" : "plain", askFirst: false, agentDoor: door)
        }
        for (caller, most) in [(BackendDeckCoreSecurityCaller.local, 300), (key(true), 300), (key(false), 30)] {
            for number in 1...most {
                let done = await control.call(name: tool.wireName, arguments: .object([]), options: .init(caller: caller)); XCTAssertTrue(done.ok, "\(number) " + (done.error ?? ""))
            }
            let over = await control.call(name: tool.wireName, arguments: .object([]), options: .init(caller: caller)); XCTAssertEqual(over.refusal, .rateLimited)
        }
        XCTAssertEqual(BackendDeckCoreSecurityBudgets().hootChanges.limit, 300)
        XCTAssertEqual(BackendDeckCoreSecurityBudgets(changes: .init(limit: 2, windowMilliseconds: 1)).hootChanges.limit, 2, "one stated limit holds for everyone")
    }

    func testPlainShellsCountForNoneOfTheThreeLimitsOfAISessions() async throws {
        let tool = try definition("sessions.start").spec
        let control = try control([.init(tool: tool, summary: { _, _ in "Start" }, run: { _, _ in .init(value: .bool(true)) })], in: try directory())
        func start(_ provider: String) async -> BackendDeckCoreSecurityCallResult {
            await control.call(name: tool.wireName, arguments: .object([.init("provider", .string(provider))]))
        }
        for _ in 0..<8 { let shell = await start("shell"); XCTAssertTrue(shell.ok, shell.error ?? "") }
        for _ in 0..<5 { let chat = await start("claude"); XCTAssertTrue(chat.ok, chat.error ?? "") }
        let sixth = await start("claude"); XCTAssertEqual(sixth.refusal, .rateLimited)
        let shell = await start("shell"); XCTAssertTrue(shell.ok)

        func row(_ id: Int, _ provider: String, _ folder: String) -> NativeRPCValue {
            .object([.init("id", .string("\(id)")), .init("cwd", .string(folder)), .init("provider", .string(provider)), .init("exitCode", .null)])
        }
        let shells = (0..<7).map { row($0, "shell", "/work/api") }
        XCTAssertNil(try BackendDeckCoreCatalogueBuiltins.requireStartRoom(cwd: "/work/api", sessions: shells, startedByCaller: { _ in true }))
        // 31 Dec: an AI's second chat in one folder starts while the first works; the answer names the first.
        XCTAssertNotNil(try BackendDeckCoreCatalogueBuiltins.requireStartRoom(cwd: "/work/api", sessions: shells + [row(8, "claude", "/work/api")], startedByCaller: { _ in true }))
        let five = (0..<5).map { row($0, "claude", "/work/\($0)") }
        XCTAssertThrowsError(try BackendDeckCoreCatalogueBuiltins.requireStartRoom(cwd: "/work/api", sessions: five, startedByCaller: { _ in true }))
    }

    func testATerminalKeepsTheTitleItWasGiven() {
        let terminal = BackendCreateSessionInput(cwd: "/work/api", provider: "shell")
        XCTAssertEqual(BackendCompositionProductionBindings.terminalTitle(terminal, title: " Build\nlog "), "Build log")
        XCTAssertNil(BackendCompositionProductionBindings.terminalTitle(terminal, title: nil)); XCTAssertNil(BackendCompositionProductionBindings.terminalTitle(terminal, title: "  "))
        var ai = BackendCreateSessionInput(cwd: "/work/api", provider: "claude"); ai.chat = false
        let sender = BackendTeamChatSender(id: "hoot", name: "Hoot")
        let kept = BackendCompositionProductionBindings.chatJobInput(ai, sender: sender, title: "Fix it")
        XCTAssertEqual(BackendCompositionProductionBindings.terminalTitle(kept, title: "Fix it"), "Fix it", "an AI in a terminal too")
        let chat = BackendCompositionProductionBindings.chatJobInput(.init(cwd: "/work/api", provider: "claude"), sender: sender, title: "Fix it")
        XCTAssertNil(BackendCompositionProductionBindings.terminalTitle(chat, title: "Fix it")); XCTAssertEqual(chat.teamJob?.title, "Fix it")
    }

    func testTwoHundredKeysInOneCall() throws {
        XCTAssertEqual(try BackendDeckToolsSessionsTyping.resolveKeys(.array(Array(repeating: .string("down"), count: 200))).count, 200)
        XCTAssertThrowsError(try BackendDeckToolsSessionsTyping.resolveKeys(.array(Array(repeating: .string("down"), count: 201))))
    }

    /// The start-up check refuses a tool nobody listed; the lists and the area know the new one.
    func testTheNewToolIsListedWhereAToolMustBe() throws {
        XCTAssertTrue(try BackendDeckToolsRegistration.expectedIDs(supplied: [BackendCommandTools.id]).contains(BackendCommandTools.id))
        XCTAssertFalse(try BackendDeckToolsRegistration.expectedIDs(supplied: []).contains(BackendCommandTools.id))
        XCTAssertEqual(BackendDeckCoreCatalogueDescribe.areaOf(BackendCommandTools.id), "sessions")
        XCTAssertTrue(BackendDeckCoreCatalogueDescribe.compactListed("commands_run"))
        XCTAssertTrue(BackendDeckCoreSecurityControl.refusedWhileDriving(BackendCommandTools.id))
        XCTAssertFalse(BackendOrdinarySessionToolGrant.names.contains(BackendCommandTools.id))
        let tool = try BackendCommandTools.tool()
        XCTAssertEqual(tool.wireName, "commands_run"); XCTAssertEqual(tool.tier, .act)
        XCTAssertEqual(tool.inputSchema["properties"].fields?.map(\.key), ["folder", "command", "timeoutSeconds", "title", "id", "offset"])
    }
}

private actor CommandEventsSurface: BackendDeckCoreEventsDetectionSurface {
    var queued: [NativeRPCValue] = []
    func notificationSessions() -> [NativeRPCValue] {
        [.object([.init("id", .string("s1")), .init("title", .string("swift build")), .init("provider", .string("shell")), .init("tabKey", .string(BackendCommandKey(owner: "key:lark").value))])]
    }
    func notificationScreen(sessionId: String) -> String? { "Compiling 3 of 9" }
    func notificationAnswer(session: NativeRPCValue) -> NativeRPCValue? { nil }
    func enqueue(_ event: NativeRPCValue) -> Bool { queued.append(event); return true }
}
final class CommandEventTests: XCTestCase {
    func testOnlyTheEndOfACommandIsNewsAndItCarriesTheExitCode() async {
        let surface = CommandEventsSurface(), clock = BackendDeckCoreEventsTestClock()
        let detector = BackendDeckCoreEventsDetector(surface: surface, starterOf: { _ in "key:lark" }, enqueue: { _, event, _ in await surface.enqueue(event) }, clock: clock)
        await detector.noteStatus(sessionId: "s1", status: "working"); await detector.noteStatus(sessionId: "s1", status: "completed")
        await detector.noteStatus(sessionId: "s1", status: "input"); await detector.awaitIdle()
        await detector.noteExit(sessionId: "s1", exitCode: 2); await detector.awaitIdle()
        let events = await surface.queued
        XCTAssertEqual(events.count, 1); XCTAssertEqual(events.first?["type"].string, "exited"); XCTAssertEqual(events.first?["exitCode"].number, 2)
        XCTAssertEqual(events.first?["sessionName"].string, "swift build"); XCTAssertEqual(events.first?["suggestedTool"].string, "commands_run")
        await detector.stop()
    }
}
