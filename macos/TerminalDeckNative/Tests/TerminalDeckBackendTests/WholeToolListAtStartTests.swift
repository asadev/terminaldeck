import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// 27 Dec: an AI app keeps the first list it gets, so the door gives none before every tool of the start is registered.
final class WholeToolListAtStartTests: XCTestCase {
    private static func object(_ rows: (String, NativeRPCValue)...) -> NativeRPCValue { .object(rows.map { .init($0.0, $0.1) }) }

    private struct Door {
        let server: BackendDeckCoreSecurityServer, control: BackendDeckCoreSecurityControl, access: BackendDeckCoreSecurityAccessKeyDoor
        let key: String?, gate: BackendDeckCoreToolSetGate, lines: Lines, directory: URL
    }
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock(); private var held: [String] = []
        func add(_ line: String) { lock.withLock { held.append(line) } }
        var all: [String] { lock.withLock { held } }
        func first() async throws -> String {
            for _ in 0..<200 { if let line = all.first { return line }; try await Task.sleep(for: .milliseconds(10)) }
            throw NativeRPCError(code: "no-line", message: "No log line was written")
        }
    }
    private func policy(_ id: String) throws -> BackendDeckCoreSecurityToolPolicy {
        let tool = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"), description: id, inputSchema: Self.object(("type", .string("object"))), tier: .read)
        return BackendDeckCoreSecurityToolPolicy(tool: tool, summary: { _, _ in id }, run: { _, _ in .init(value: .string("answer of " + id)) })
    }
    private func door(_ gate: BackendDeckCoreToolSetGate) async throws -> Door {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WholeList-" + UUID().uuidString), lines = Lines()
        let keys = BackendDeckCoreSecurityAccessKeys(directory: directory)
        let made = try await keys.create(.object([.init("name", .string("App")), .init("level", .string("full"))]))
        _ = try await keys.setInternet(.bool(true))
        let access = BackendDeckCoreSecurityAccessKeyDoor(keys: keys)
        await access.activate()
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: directory.appendingPathComponent("log")), consent: .init(ask: { _ in false }), policies: [try policy("early.one")])
        let server = BackendDeckCoreSecurityServer(control: control, keys: access, ownPorts: .init(), toolSet: gate)
        gate.begin(count: { await control.tools().count }, report: { lines.add($0) })
        return .init(server: server, control: control, access: access, key: made["key"].string, gate: gate, lines: lines, directory: directory)
    }
    private func close(_ door: Door) async {
        await door.access.stop()
        try? FileManager.default.removeItem(at: door.directory)
    }
    private static func ask(_ door: Door, _ method: String, _ params: NativeRPCValue = .object([]), held: Double = 0) async throws -> NativeRPCValue {
        let body = try Self.object(("jsonrpc", .string("2.0")), ("id", .number(1)), ("method", .string(method)), ("params", params)).encodedJSON()
        let answer = await door.server.answerRelayMarked(authorization: nil, pathKey: door.key, userAgent: "App", protocolVersion: nil, body: body, heldMilliseconds: held, cancellation: .init())
        return try NativeRPCValue.parseJSON(answer.response.body)["result"]
    }
    private func names(_ result: NativeRPCValue) -> Set<String> { Set((result["tools"].elements ?? []).compactMap { $0["name"].string }) }

    func testAListAskedDuringTheStartHasEveryTool() async throws {
        let door = try await door(.init(limit: 30, afterApp: 30))
        async let early = Self.ask(door, "tools/list")
        try await Task.sleep(for: .milliseconds(100))
        try await door.control.register([try policy("app.late")])
        door.gate.finished(.app)
        try await Task.sleep(for: .milliseconds(100))
        try await door.control.register([try policy("cloud.late")])
        door.gate.finished(.cloud)
        let list = try await early
        XCTAssertEqual(names(list), ["early_one", "app_late", "cloud_late"])
        let line = try await door.lines.first()
        XCTAssertTrue(line.hasPrefix("tools door: all 3 tools are registered"), line)
        await close(door)
    }

    func testACallForALateToolWorksWhenAskedAtOnce() async throws {
        let door = try await door(.init(limit: 30, afterApp: 30))
        async let early = Self.ask(door, "tools/call", Self.object(("name", .string("cloud_late")), ("arguments", .object([]))))
        try await Task.sleep(for: .milliseconds(100))
        try await door.control.register([try policy("cloud.late")])
        door.gate.finished(.cloud); door.gate.finished(.app)
        let answer = try await early
        XCTAssertNotEqual(answer["isError"].bool, true)
        XCTAssertTrue(answer.compact.contains("answer of cloud.late"), answer.compact)
        await close(door)
    }

    func testAPartThatNeverReportsHoldsTheDoorOnlyToTheLimit() async throws {
        let whole = try await door(.init(limit: 0.3, afterApp: 30))
        let first = try await Self.ask(whole, "tools/list")
        XCTAssertEqual(names(first), ["early_one"])
        let line = try await whole.lines.first()
        XCTAssertTrue(line.hasPrefix("tools door: answered with 1 tools"), line)
        XCTAssertTrue(line.hasSuffix("still not registered: the Cloud tools and the app's own tools."), line)
        _ = try await Self.ask(whole, "tools/list")
        XCTAssertEqual(whole.lines.all.count, 1, "one line, however many ask")
        await close(whole)
        // The app's tools are there and only the network is slow: the shorter limit counts.
        let cloud = try await door(.init(limit: 30, afterApp: 0.3))
        cloud.gate.finished(.app)
        _ = try await Self.ask(cloud, "tools/list")
        let said = try await cloud.lines.first()
        XCTAssertTrue(said.hasSuffix("still not registered: the Cloud tools."), said)
        await close(cloud)
    }

    func testACloudThatDoesNotAnswerIsAskedOnceMoreAndNeverCalledWhole() async throws {
        // The second read answers: the list has the Cloud tools.
        let back = try await door(.init(limit: 30, afterApp: 30)), reads = Lines(), late = try policy("cloud.late")
        back.gate.finished(.app)
        async let early = Self.ask(back, "tools/list")
        await back.gate.settleCloud(retryAfter: 0.1) {
            reads.add("read")
            guard reads.all.count == 2 else { return false }
            return (try? await back.control.register([late])) != nil
        }
        let list = try await early
        XCTAssertEqual(names(list), ["early_one", "cloud_late"])
        let whole = try await back.lines.first()
        XCTAssertTrue(whole.hasPrefix("tools door: all 2 tools are registered"), whole)
        await close(back)
        // No answer twice: the door opens at once, and the line says what is not there.
        let offline = try await door(.init(limit: 30, afterApp: 30)), began = ContinuousClock.now
        await offline.gate.settleCloud(retryAfter: 0.1) { false }
        XCTAssertFalse(offline.gate.isOpen, "the app's own tools are still waited for")
        offline.gate.finished(.app)
        XCTAssertTrue(offline.gate.isOpen)
        let short = try await Self.ask(offline, "tools/list")
        XCTAssertEqual(names(short), ["early_one"])
        XCTAssertLessThan(began.duration(to: .now), .seconds(10))
        let line = try await offline.lines.first()
        XCTAssertTrue(line.hasPrefix("tools door: answered with 1 tools") && line.hasSuffix("still not registered: the Cloud tools."), line)
        await close(offline)
    }

    func testADoorThatOpensBetweenTheTwoQuestionsIsServing() async {
        let serving = BackendRelayMCPServing(), asked = Lines()
        serving.setProvider { asked.add("serving?"); return asked.all.count > 1 }
        serving.setPausing { false }
        let word = await serving.word()
        XCTAssertEqual(word, .serving)
    }

    func testAnOpenDoorDoesNotWaitAndPingNeverDoes() async throws {
        let door = try await door(.init(limit: 30, afterApp: 30))
        let began = ContinuousClock.now
        _ = try await Self.ask(door, "ping")
        door.gate.finished(.app); door.gate.finished(.cloud)
        XCTAssertTrue(door.gate.isOpen)
        _ = try await Self.ask(door, "tools/list")
        XCTAssertLessThan(began.duration(to: .now), .seconds(5))
        await close(door)
    }

    /// The relay already held this call for 45 seconds: 5 more at the door, then it is answered while its caller listens.
    func testACallerThatCanWaitNoLongerIsAnswered() async throws {
        let door = try await door(.init(limit: 60, afterApp: 60))
        let began = ContinuousClock.now
        let list = try await Self.ask(door, "tools/list", held: 45_000)
        XCTAssertEqual(names(list), ["early_one"])
        XCTAssertLessThan(began.duration(to: .now), .seconds(10))
        XCTAssertFalse(door.gate.isOpen, "the next caller still waits for the whole set")
        await close(door)
    }

    /// The relay holds the callers of a starting app: it hears "serving" only once the tools are all there.
    func testTheRelayHearsServingOnlyWithTheWholeSet() async throws {
        let door = try await door(.init(limit: 30, afterApp: 30))
        let serving = BackendRelayMCPServing(), board = BackendCompositionRelaySwitchboard(serving: serving, toolSet: door.gate), told = Lines()
        serving.setProvider { await board.isServing() }
        serving.setPausing { await board.isPausing() }
        try await board.install(door.server)
        let starting = await serving.word()
        XCTAssertEqual(starting, .pause)
        serving.setFollower { told.add("changed") }
        door.gate.finished(.app); door.gate.finished(.cloud)
        _ = try await told.first()
        let whole = await serving.word()
        XCTAssertEqual(whole, .serving)
        // The switch off stays "off", also during a start.
        let closed = BackendCompositionRelaySwitchboard(serving: serving, toolSet: BackendDeckCoreToolSetGate())
        try await closed.install(door.server)
        _ = try await door.access.keys.setInternet(.bool(false))
        let pausing = await closed.isPausing(), on = await closed.isServing()
        XCTAssertFalse(pausing); XCTAssertFalse(on)
        await close(door)
    }

    /// 31 Dec: a tool that is there answers although the Cloud does not; a list, and a tool that is not there, still wait.
    func testACallToAReadyToolDoesNotWaitForTheCloud() async throws {
        let door = try await door(.init(limit: 60, afterApp: 60)), began = ContinuousClock.now
        async let early = Self.ask(door, "tools/call", Self.object(("name", .string("early_one")), ("arguments", .object([]))))
        try await Task.sleep(for: .milliseconds(100))
        door.gate.finished(.app)
        let answer = try await early
        XCTAssertTrue(answer.compact.contains("answer of early.one"), answer.compact)
        XCTAssertLessThan(began.duration(to: .now), .seconds(20))
        XCTAssertFalse(door.gate.isOpen, "a list still waits for the Cloud tools")
        XCTAssertTrue(door.lines.all.isEmpty, "a call to a ready tool is not a short list")
        async let late = Self.ask(door, "tools/call", Self.object(("name", .string("cloud_late")), ("arguments", .object([]))))
        try await Task.sleep(for: .milliseconds(100))
        try await door.control.register([try policy("cloud.late")])
        door.gate.finished(.cloud)
        let second = try await late
        XCTAssertTrue(second.compact.contains("answer of cloud.late"), second.compact)
        await close(door)
    }

    /// 31 Dec: the relay says that the caller has gone; the call it held here ends at once instead of at the limit.
    func testACallerThatLeavesTheRelayEndsItsCall() async throws {
        let door = try await door(.init(limit: 60, afterApp: 60)), gone = BackendMCPCancellation(), began = ContinuousClock.now
        let board = BackendCompositionRelaySwitchboard(serving: BackendRelayMCPServing(), toolSet: door.gate)
        try await board.install(door.server)
        let body = try Self.object(("jsonrpc", .string("2.0")), ("id", .number(1)), ("method", .string("tools/list")), ("params", .object([]))).encodedJSON()
        let head = BackendRelayPacketCodec.MCPRequestHead(pathKey: door.key, authorization: nil, protocolVersion: nil, userAgent: "App")
        let call = Task { await BackendRelayCaller.$gone.withValue(gone) { await board.answer(head, body: body) } }
        try await Task.sleep(for: .milliseconds(100))
        gone.cancel()
        _ = await call.value
        XCTAssertLessThan(began.duration(to: .now), .seconds(20))
        XCTAssertFalse(door.gate.isOpen)
        await close(door)
    }

    func testACallerThatLeavesDoesNotStayWaiting() async {
        let gate = BackendDeckCoreToolSetGate(limit: 60, afterApp: 60), gone = BackendMCPCancellation()
        let waiting = Task { await gate.wait(cancellation: gone) }
        try? await Task.sleep(for: .milliseconds(50))
        gone.cancel()
        await waiting.value
        XCTAssertFalse(gate.isOpen)
    }
}
