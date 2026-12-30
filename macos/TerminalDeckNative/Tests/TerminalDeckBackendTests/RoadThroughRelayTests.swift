import Foundation
import Network
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// 26 Dec: the road of a connected AI app through the relay. What this Mac tells the relay, what it answers when it
/// cannot take a call, and that no wait is longer than Claude listens (60 seconds).
final class RoadThroughRelayTests: XCTestCase {
    private func object(_ rows: (String, NativeRPCValue)...) -> NativeRPCValue { .object(rows.map { .init($0.0, $0.1) }) }

    // MARK: What the relay is told

    func testTheThreeWordsAndWhatTodaysRelayReadsInThem() {
        XCTAssertEqual(BackendRemoteRelayClient.reachPayload(.serving), Data([1, 32]), "serving, and the calls it answers at once")
        XCTAssertEqual(BackendRemoteRelayClient.reachPayload(.off), Data([0]))
        XCTAssertEqual(BackendRemoteRelayClient.reachPayload(.pause), Data([2]), "not 1, so an older relay takes it as not serving")
    }

    func testStartingAndQuittingArePausesAndOnlyTheSwitchIsOff() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Road-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let serving = BackendRelayMCPServing(), board = BackendCompositionRelaySwitchboard(serving: serving)
        serving.setProvider { await board.isServing() }
        serving.setPausing { await board.isPausing() }
        let starting = await serving.word()
        XCTAssertEqual(starting, .pause)
        let keys = BackendDeckCoreSecurityAccessKeys(directory: directory.appendingPathComponent("keys"))
        let door = BackendDeckCoreSecurityAccessKeyDoor(keys: keys)
        await door.activate()
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: directory.appendingPathComponent("log")), consent: .init(ask: { _ in false }), policies: [])
        try await board.install(BackendDeckCoreSecurityServer(control: control, keys: door, ownPorts: .init()))
        let off = await serving.word()
        XCTAssertEqual(off, .off, "the switch is off")
        _ = try await keys.setInternet(.bool(true))
        let on = await serving.word()
        XCTAssertEqual(on, .serving)
        try await board.install(nil)
        let quitting = await serving.word()
        XCTAssertEqual(quitting, .pause)
        await door.stop()
        let unwired = await BackendRelayMCPServing().word()
        XCTAssertEqual(unwired, .off)
    }

    func testAPauseThatBecomesOffIsSaidAgain() async {
        let teller = BackendRelayTeller<BackendRelayMCPServing.Word>(), now = Box(BackendRelayMCPServing.Word.pause), said = Box([BackendRelayMCPServing.Word]())
        for word in [BackendRelayMCPServing.Word.pause, .pause, .off, .serving] {
            now.value = word
            await teller.tell(read: { now.value }, live: { true }, send: { word in said.change { $0.append(word) } })
        }
        XCTAssertEqual(said.value, [.pause, .off, .serving])
    }

    // MARK: A call that is not taken is answered

    func testTheCallAfterTheLastPlaceHearsBusyAndAFailureIsNeverNotFound() async throws {
        let relay = FakeRelay(), port = try await relay.start()
        defer { relay.stop() }
        let identity = BackendRemoteHostIdentity(hostSecret: Data(repeating: 7, count: 32), keys: .generate())
        let client = try BackendRemoteRelayClient(url: "ws://127.0.0.1:\(port)", identity: identity, aiAppsOnly: { _, body in
            if body == Data("fail".utf8) { throw NativeRPCError(code: "made-up", message: "made up") }
            try await Task.sleep(for: .seconds(60))
            return .init(status: 200, contentType: "application/json", body: Data("{}".utf8))
        })
        await client.start()
        let up = await client.ready()
        XCTAssertTrue(up)
        func ask(_ number: Int, _ body: String) throws -> Data {
            let channel = Data(repeating: 0, count: 15) + Data([UInt8(number)])
            let payload = try BackendRelayPacketCodec.encodeMCPRequest(head: .init(pathKey: nil, authorization: nil, protocolVersion: nil, userAgent: nil), body: Data(body.utf8))
            return try BackendRelayPacketCodec.encodeEnvelope(kind: .mcpRequest, channel: channel, payload: payload)
        }
        relay.send(try ask(200, "fail"))
        let failed = try await relay.reply(200)
        XCTAssertEqual(failed.head?.status, 503, "Claude tries again after a 503 and gives up after a 404")
        for number in 0..<BackendRelayPacketCodec.maximumMCPInFlight { relay.send(try ask(number, "wait")) }
        relay.send(try ask(100, "one more"))
        let busy = try await relay.reply(100)
        XCTAssertEqual(busy.head?.status, 429)
        XCTAssertTrue(String(decoding: busy.chunk, as: UTF8.self).contains("Try again in a moment"))
        await client.stop()
    }

    // MARK: No wait is longer than the road

    func testWaitsAreCappedForTheRoad() throws {
        func capped(_ name: String, _ arguments: NativeRPCValue, road: Double = 50) -> NativeRPCValue { BackendMCPRoad.capped(name: name, arguments: arguments, road: road) }
        XCTAssertEqual(capped("sessions_wait", object(("sessionId", .string("s")), ("timeoutSeconds", .number(240))))["timeoutSeconds"], .number(50))
        XCTAssertEqual(capped("notifications.wait", object(("timeoutSeconds", .number(120))))["timeoutSeconds"], .number(50))
        XCTAssertEqual(capped("lead_answer", object(("ticket", .string("t"))))["timeoutSeconds"], .number(45), "its usual 80 is too long as well")
        XCTAssertEqual(capped("fixed_check", object(("wait", .number(120))))["wait"], .number(45))
        // Inside the runner, also when the arguments came as text.
        let run = capped("tools_run", object(("name", .string("sessions_wait")), ("arguments", .string(#"{"sessionId":"s","timeoutSeconds":200}"#))))
        XCTAssertEqual(run["arguments"]["timeoutSeconds"], .number(50))
        XCTAssertEqual(run["arguments"]["sessionId"], .string("s"))
        let look = capped("tools_look", object(("name", .string("sessions_wait")), ("arguments", object(("timeoutSeconds", .number(200))))))
        XCTAssertEqual(look["arguments"]["timeoutSeconds"], .number(50), "the runner that only looks is capped like the other one")
        XCTAssertEqual(capped("tools_look", object(("ticket", .string("call-1")))), object(("ticket", .string("call-1"))))
        // What fits, what is wrong and what does not wait are left exactly as they came.
        for (name, arguments) in [("sessions_wait", object(("timeoutSeconds", .number(30)))), ("sessions_wait", object(("sessionId", .string("s")))),
                                  ("sessions_wait", object(("timeoutSeconds", .string("long")))), ("files_read", object(("timeoutSeconds", .number(900)))), ("notifications_wait", .missing)] {
            XCTAssertEqual(capped(name, arguments), arguments)
        }
        // The relay held the call while the app restarted: that time counts.
        XCTAssertEqual(BackendMCPRoad.seconds(held: nil), 50)
        XCTAssertEqual(BackendMCPRoad.seconds(held: "30400.0"), 19)
        XCTAssertEqual(BackendMCPRoad.seconds(held: "45000"), 10)
        XCTAssertEqual(capped("notifications_wait", .missing, road: 19)["timeoutSeconds"], .number(19))
        XCTAssertTrue(BackendMCPRoad.capsWait(name: "tools_run", arguments: object(("name", .string("sessions.wait")))))
        XCTAssertTrue(BackendMCPRoad.capsWait(name: "tools.look", arguments: object(("name", .string("sessions_wait")))))
        XCTAssertFalse(BackendMCPRoad.capsWait(name: "made_up_wait", arguments: .null), "an unknown waiting tool stays under the call budget")
    }

    func testTheHeldTimeTravelsAndOldHeadsStayTheSame() throws {
        let plain = BackendRelayPacketCodec.MCPRequestHead(pathKey: nil, authorization: "a", protocolVersion: nil, userAgent: nil)
        XCTAssertFalse(plain.value.has("heldMs"))
        let held = BackendRelayPacketCodec.MCPRequestHead(pathKey: nil, authorization: "a", protocolVersion: nil, userAgent: nil, heldMilliseconds: 31_000)
        let back = BackendRelayPacketCodec.decodeMCPRequest(try BackendRelayPacketCodec.encodeMCPRequest(head: held, body: Data("{}".utf8)))
        XCTAssertEqual(back?.head, held)
    }

    /// The same call: capped when it came through the relay, as asked on this Mac.
    func testACallThroughTheRelayIsCapped() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Road-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = BackendDeckCoreSecurityAccessKeys(directory: directory)
        let made = try await keys.create(.object([.init("name", .string("Road app")), .init("level", .string("full"))]))
        _ = try await keys.setInternet(.bool(true))
        let door = BackendDeckCoreSecurityAccessKeyDoor(keys: keys)
        await door.activate()
        let seen = Box([NativeRPCValue]())
        let tool = try BackendMCPTool(id: "sessions.wait", wireName: "sessions_wait", description: "Wait", inputSchema: object(("type", .string("object"))), tier: .read)
        let policy = BackendDeckCoreSecurityToolPolicy(tool: tool, summary: { _, _ in "Wait" }, run: { args, _ in seen.change { $0.append(args["timeoutSeconds"]) }; return .init(value: .null) })
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: directory.appendingPathComponent("log")), consent: .init(ask: { _ in false }), policies: [policy])
        let server = BackendDeckCoreSecurityServer(control: control, keys: door, ownPorts: .init())
        let body = object(("jsonrpc", .string("2.0")), ("id", .number(1)), ("method", .string("tools/call")),
                          ("params", object(("name", .string("sessions_wait")), ("arguments", object(("timeoutSeconds", .number(200)))))))
        _ = await server.answerRelayMarked(authorization: nil, pathKey: made["key"].string, userAgent: "Road", protocolVersion: nil, body: try body.encodedJSON(), cancellation: .init())
        _ = await server.answerRelayMarked(authorization: nil, pathKey: made["key"].string, userAgent: "Road", protocolVersion: nil, body: try body.encodedJSON(),
                                           heldMilliseconds: 30_000, cancellation: .init())
        let here = await door.grant(credential: made["key"].string, via: "this-mac")
        let grant = try XCTUnwrap(here)
        _ = await server.serve(parsed: body, headers: ["content-type": "application/json", "accept": "application/json, text/event-stream"], grant: grant, cancellation: .init())
        XCTAssertEqual(seen.value, [.number(50), .number(20), .number(200)])
        await door.stop()
    }
}

private final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock(); private var held: Value
    init(_ value: Value) { held = value }
    var value: Value { get { lock.withLock { held } } set { lock.withLock { held = newValue } } }
    func change(_ body: (inout Value) -> Void) { lock.withLock { body(&held) } }
}

/// A relay on this machine: it can send packets to the Mac that dialled it, and keeps what the Mac answers.
private final class FakeRelay: @unchecked Sendable {
    private let queue = DispatchQueue(label: "road-fake-relay"), lock = NSLock()
    private var got: [Data] = [], mac: NWConnection?, listener: NWListener?
    func start() async throws -> Int {
        let ws = NWProtocolWebSocket.Options(); ws.autoReplyPing = true
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters), ready = BackendServersSSHOnce<Int>()
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.withLock { self.mac = connection }
            connection.start(queue: self.queue); self.read(connection)
        }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: if let port = listener.port { ready.finish(.success(Int(port.rawValue))) }
            case .failed(let error): ready.finish(.failure(error))
            default: break
            }
        }
        listener.start(queue: queue)
        return try await ready.value()
    }
    func stop() { listener?.cancel(); lock.withLock { mac }?.cancel() }
    func send(_ packet: Data) {
        let context = NWConnection.ContentContext(identifier: "data", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
        lock.withLock { mac }?.send(content: packet, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }
    /// The Mac's answer to the call with this number (its request id ends in it).
    func reply(_ number: Int) async throws -> BackendRelayPacketCodec.MCPReplySlice {
        for _ in 0..<100 {
            let packets = lock.withLock { got }.compactMap(BackendRelayPacketCodec.decodeMCPEnvelope)
            if let packet = packets.first(where: { $0.type == 0x11 && $0.channel.last == UInt8(number) }), let slice = BackendRelayPacketCodec.decodeMCPReply(packet.payload) { return slice }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw NativeRPCError(code: "no-reply", message: "The Mac did not answer call \(number)")
    }
    private func read(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil else { return }
            if let data { self.lock.withLock { self.got.append(data) } }
            self.read(connection)
        }
    }
}
