import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 26 Dec: work that goes on after its call answered tells the key that started it, instead of being asked again.
final class WorkNewsTests: XCTestCase {
    typealias V = NativeRPCValue
    typealias News = BackendDeckKeyNews
    private func o(_ fields: [(String, V)]) -> V { BackendDeckCoreEventsSupport.object(fields) }
    private let caller = BackendDeckCoreSecurityCaller(kind: .key, tiers: [.read, .act, .alter], keyID: "lark", askFirst: false, agentDoor: true)
    private func answer(_ value: V, ok: Bool = true) -> BackendDeckCoreSecurityCallResult { .init(ok: ok, value: value, error: ok ? nil : "no", refusal: nil, row: .null) }
    private func hub() -> BackendDeckCoreEventsHub {
        BackendDeckCoreEventsHub(settings: { _ in BackendDeckCoreEventsSupport.object([("mode", .string("wait"))]) }, clock: BackendDeckCoreEventsTestClock())
    }

    func testALateAnswerIsKeptOnceForItsOwnKeyAndIsNews() async {
        let clock = BackendDeckCoreSecurityTestBox<Double>(1_000), told = BackendDeckCoreSecurityTestBox<[V]>([])
        let answers = BackendDeckCoreLateAnswers(now: { clock.get() })
        await answers.setNews { key, event in XCTAssertEqual(key, "lark"); told.edit { $0.append(event) } }
        await answers.open("call-1", key: "lark", tool: "files_find")
        if case .working(let tool) = await answers.take("call-1", key: "lark") { XCTAssertEqual(tool, "files_find") } else { XCTFail("still working") }
        await answers.finish("call-1", key: "lark", tool: "files_find", result: answer(.string("found")))
        XCTAssertEqual(told.get().first?["type"].string, News.callFinished); XCTAssertEqual(told.get().first?["callTicket"].string, "call-1")
        XCTAssertFalse(told.get().first?.compact.contains("found") == true, "the news never carries the answer")
        if case .unknown = await answers.take("call-1", key: "wren") {} else { XCTFail("another key") }
        if case .answer(let result) = await answers.take("call-1", key: "lark") { XCTAssertEqual(result.value, .string("found")) } else { XCTFail("kept") }
        if case .unknown = await answers.take("call-1", key: "lark") {} else { XCTFail("once") }
        await answers.finish("call-2", key: "lark", tool: "files_find", result: answer(.null)); clock.set(1_000 + 3_601)
        if case .unknown = await answers.take("call-2", key: "lark") {} else { XCTFail("an hour") }
    }
    func testACallThatEndsBeforeItsTicketIsOpenedIsNotForgotten() async {
        let answers = BackendDeckCoreLateAnswers()
        await answers.finish("call-1", key: "lark", tool: "t", result: answer(.bool(true)))
        await answers.open("call-1", key: "lark", tool: "t")
        if case .answer = await answers.take("call-1", key: "lark") {} else { XCTFail("lost") }
    }
    func testTheTicketIsAskedForDirectlyOrThroughTheRunner() {
        let ticket = o([("ticket", .string("call-9"))])
        XCTAssertEqual(BackendDeckCoreLateAnswers.asked("tools.look", ticket), "call-9")
        XCTAssertEqual(BackendDeckCoreLateAnswers.asked("tools.run", o([("name", .string("tools_look")), ("arguments", ticket)])), "call-9")
        XCTAssertNil(BackendDeckCoreLateAnswers.asked("tools.look", ticket.setting("name", .string("files_read"))))
        XCTAssertNil(BackendDeckCoreLateAnswers.asked("files.read", ticket))
    }

    /// The whole way through the door: too slow, a ticket, the news, the answer.
    func testASlowCallThroughTheDoorIsAnsweredLater() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WorkNewsTests-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let keys = BackendDeckCoreSecurityAccessKeys(directory: directory)
        let made = try await keys.create(o([("name", .string("Lark")), ("level", .string("full")), ("askFirst", .bool(false))]), agentDoor: true)
        _ = try await keys.setInternet(.bool(true))
        let door = BackendDeckCoreSecurityAccessKeyDoor(keys: keys); await door.activate()
        let gate = BackendDeckCoreSecurityTestBox(false)
        let slow = try BackendMCPTool(id: "files.find", wireName: "files_find", description: "Fixture.", inputSchema: o([("type", .string("object"))]), tier: .read)
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: directory.appendingPathComponent("log")), consent: .init(ask: { _ in false }),
            policies: [.init(tool: slow, summary: { _, _ in "Find" }, run: { _, _ in
                while !gate.get() { try await Task.sleep(for: .milliseconds(10)) }
                return .init(value: .string("three files"))
            })] + BackendDeckCoreCatalogueDescribe.tools(catalogue: { [] }).policies, checkArguments: { _, _ in })
        let server = BackendDeckCoreSecurityServer(control: control, keys: door, ownPorts: .init())
        await server.setCallBudget(0.05)
        let told = BackendDeckCoreSecurityTestBox<[V]>([])
        await server.lateAnswers.setNews { _, event in told.edit { $0.append(event) } }
        func call(_ name: String, _ args: V) async throws -> V {
            let body = o([("jsonrpc", .string("2.0")), ("id", .number(1)), ("method", .string("tools/call")), ("params", o([("name", .string(name)), ("arguments", args)]))])
            let response = await server.answerRelay(authorization: nil, pathKey: made["key"].string, userAgent: "Fixture", protocolVersion: nil, body: try body.encodedJSON(), cancellation: .init())
            return try V.parseJSON(response.body)["result"]
        }
        let first = try await call("files_find", .object([])), text = first["content"].elements?.first?["text"].string ?? ""
        let ticket = try XCTUnwrap(try V.parseJSON(Data(text.utf8))["ticket"].string, text)
        gate.set(true)
        for _ in 0..<200 where told.get().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(told.get().first?["callTicket"].string, ticket)
        let late = try await call("tools_look", o([("ticket", .string(ticket))]))
        XCTAssertTrue(late.compact.contains("three files"), late.compact)
        let again = try await call("tools_look", o([("ticket", .string(ticket))]))
        XCTAssertEqual(again["isError"].bool, true)
        await door.stop()
    }

    func testTheToolItselfSaysToPassIdsWhenWaitingForOneThing() throws {
        let row = try XCTUnwrap(BackendDeckCoreEventsToolDefinitions.all().first { $0["id"].string == "notifications.wait" })
        XCTAssertTrue(row["description"].string?.contains("waiting for one thing, pass its id in ids") == true)
    }
    func testTwoSessionsOnOneKeyDoNotTakeEachOthersNews() async {
        // The hub's test clock stands at a fixed day; news carries the real time, and the hub drops what is older than its limit.
        let hub = hub(), at = V.number(BackendDeckCoreEventsTestClock().now())
        let mine = News.event(kind: News.deviceReady, fields: [("deviceId", .string("ios:A")), ("was", .string("ios:a"))], note: "ready").setting("at", at)
        let theirs = News.event(kind: News.callFinished, fields: [("callTicket", .string("call-7"))], note: "done").setting("at", at)
        _ = await hub.enqueue(keyId: "lark", event: theirs); _ = await hub.enqueue(keyId: "lark", event: mine)
        let first = await hub.wait(keyId: "lark", timeoutMs: 0, about: ["ios:a"])
        XCTAssertEqual(first.map { $0["type"].string }, [News.deviceReady])
        let second = await hub.wait(keyId: "lark", timeoutMs: 0, about: ["call-7"])
        XCTAssertEqual(second.map { $0["callTicket"].string }, ["call-7"], "it was still waiting")
        await hub.stop()
    }
    func testAQuestionIsRememberedUntilTheSessionGoesOn() async {
        let hub = hub()
        _ = await hub.enqueue(keyId: "lark", event: BackendDeckCoreEventsTestFixture.event(type: "needs-input", session: "his"))
        let asks = await hub.isAsked(keyId: "lark", sessionId: "his"), other = await hub.isAsked(keyId: "wren", sessionId: "his")
        XCTAssertTrue(asks); XCTAssertFalse(other)
        _ = await hub.enqueue(keyId: "lark", event: BackendDeckCoreEventsTestFixture.event(type: "finished", session: "his"))
        let over = await hub.isAsked(keyId: "lark", sessionId: "his"); XCTAssertFalse(over)
        await hub.stop()
    }

    func testADevelopmentServerTellsWhenItIsReadyAndWhenItStops() async {
        let told = BackendDeckCoreSecurityTestBox<[V]>([])
        func state(_ status: String, _ more: [(String, V)] = []) -> V { o([("folder", .string("/work/site")), ("status", .string(status)), ("sessionId", .string("web"))] + more) }
        let follower = BackendDevServerFollower(folder: "/work/site/", session: "web") { event in told.edit { $0.append(event) } }
        await follower.take(state("starting")); await follower.take(state("ready", [("url", .string("http://localhost:3000"))])); await follower.take(state("ready"))
        await follower.take(o([("folder", .string("/work/other")), ("status", .string("failed"))]))
        let over = await follower.take(o([("folder", .string("/work/site")), ("status", .string("idle"))])); XCTAssertTrue(over)
        await follower.take(state("ready"))
        XCTAssertEqual(told.get().map { $0["type"].string }, [News.serverReady, News.serverStopped])
        XCTAssertEqual(told.get().first?["url"].string, "http://localhost:3000")
        XCTAssertTrue(told.get().allSatisfy { News.valid($0) && $0["sessionId"].string == "web" })

        let failed = BackendDeckCoreSecurityTestBox<[V]>([])
        let bad = BackendDevServerFollower(folder: "/work/site", session: "web") { event in failed.edit { $0.append(event) } }
        await bad.take(state("failed", [("message", .string("Port 3000 is taken."))]))
        XCTAssertEqual(failed.get().first?["type"].string, News.serverFailed); XCTAssertTrue(failed.get().first?["note"].string?.contains("Port 3000 is taken.") == true)
    }

    func testASlowSimulatorAnswersStillStartingAndThenItsNewId() async throws {
        let service = SlowDevice(), told = BackendDeckCoreSecurityTestBox<[V]>([])
        var context = BackendDeckToolsMachinesPortContext()
        context.news = { event in told.edit { $0.append(event) } }
        let early = try await BackendDeckDeviceStart.boot("android:Pixel", name: "Pixel", waits: 0.05, service: service, context: context)
        XCTAssertNil(early)
        await service.finish(o([("ok", .bool(true)), ("id", .string("emulator-5554"))]))
        for _ in 0..<200 where told.get().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(told.get().first?["type"].string, News.deviceReady); XCTAssertEqual(told.get().first?["deviceId"].string, "emulator-5554")
        XCTAssertTrue(News.about(told.get().first ?? .null).isSuperset(of: ["emulator-5554", "android:Pixel"]), "the id it was started with finds it too")

        let second = SlowDevice(); told.set([])
        _ = try await BackendDeckDeviceStart.boot("android:Pixel", name: "Pixel", waits: 0.05, service: second, context: context)
        await second.finish(o([("ok", .bool(false)), ("message", .string("No room left."))]))
        for _ in 0..<200 where told.get().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(told.get().first?["type"].string, News.deviceFailed); XCTAssertTrue(told.get().first?["note"].string?.contains("No room left.") == true)
    }
}

/// A device whose start ends when the test says so.
private actor SlowDevice: BackendDeckToolsMachinesDeviceService {
    typealias V = NativeRPCValue
    private let base = BackendDeckToolsMachinesPortDevices()
    private var result: V?
    func finish(_ value: V) { result = value }
    func boot(_ id: String) async throws -> V {
        while true { if let result { return result }; try await Task.sleep(for: .milliseconds(10)) }
    }
    func unavailable() async -> String? { await base.unavailable() }
    func list() async throws -> [V] { await base.list() }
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
