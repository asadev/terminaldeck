import Foundation
import Darwin
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Uses the real chat restart, authenticated host stream, persistent MCP caller and core relay.
/// Only the provider executable and the final read handler are scratch stand-ins.
final class Fin31LeaseOptionsTests: XCTestCase, @unchecked Sendable {
    private static let codex = #"""
    #!/usr/bin/python3
    import json, os, sys
    conversation = None
    turn = 0
    def send(value): print(json.dumps(value), flush=True)
    for line in sys.stdin:
        row = json.loads(line)
        method = row.get('method')
        if method == 'initialize': send({'id':row['id'],'result':{}})
        elif method in ['thread/start', 'thread/resume']:
            requested = row.get('params', {}).get('threadId')
            if requested and (not os.path.exists('saved-conversation') or open('saved-conversation').read() != requested):
                send({'id':row['id'],'error':{'message':'Thread not found'}})
            else:
                conversation = requested or ('scratch-' + str(os.getpid()))
                send({'id':row['id'],'result':{'thread':{'id':conversation}}})
        elif method == 'thread/read':
            send({'id':row['id'],'result':{'thread':{'id':row['params']['threadId'],'cwd':open('thread-cwd').read(),'turns':[]}}})
        elif method == 'turn/start':
            turn += 1
            open('saved-conversation', 'w').write(conversation)
            send({'id':row['id'],'result':{'turn':{'id':str(turn)}}})
            send({'method':'item/completed','params':{'threadId':conversation,'turnId':str(turn),'item':{'id':'answer-' + str(turn),'type':'agentMessage','text':'Scratch complete'}}})
            send({'method':'turn/completed','params':{'threadId':conversation,'turn':{'id':str(turn),'status':'completed'}}})
        elif method == 'mcpServerStatus/list': send({'id':row['id'],'result':{'data':[]}})
        elif 'id' in row: send({'id':row['id'],'result':{}})
    """#

    private final class Observed: @unchecked Sendable {
        private let lock = NSLock()
        private weak var server: BackendHOSTServer?
        private var next: (Int32, XCTestExpectation)?
        private var earlier: BackendHOSTProtocol.Snapshot?
        private var calls: [BackendMCPCallContext] = []
        func connect(_ server: BackendHOSTServer) { lock.withLock { self.server = server } }
        func ready(_ meta: BackendSessionMeta) { lock.withLock { server }?.notifyMetadataChanged(sessionID: meta.id) }
        func expectRestart(from pid: Int32, receipt: XCTestExpectation) { lock.withLock { next = (pid, receipt) } }
        func receive(_ snapshot: BackendHOSTProtocol.Snapshot) {
            let receipt = lock.withLock { () -> XCTestExpectation? in
                guard let (previous, receipt) = next, let pid = snapshot.pid, pid != previous else { return nil }
                next = nil; return receipt
            }
            receipt?.fulfill()
        }
        func useEarlier(_ snapshot: BackendHOSTProtocol.Snapshot?) { lock.withLock { earlier = snapshot } }
        func snapshot(or current: BackendHOSTProtocol.Snapshot) -> BackendHOSTProtocol.Snapshot { lock.withLock { earlier ?? current } }
        func note(_ context: BackendMCPCallContext) { lock.withLock { calls.append(context) } }
        var contexts: [BackendMCPCallContext] { lock.withLock { calls } }
    }

    private struct Fixture {
        let root: URL
        let manager: BackendPTYManager
        let service: BackendHOSTChats
        let server: BackendHOSTServer
        let client: BackendHOSTClient
        let frontend: BackendHOSTChatClient
        let mcp: BackendHOSTMCPPersistence
        let lease: BackendPreparedToolLease
        let tools: BackendHOSTAppRelayClient
        let session: BackendSessionMeta
        let observed: Observed
    }

    private func fixture() async throws -> Fixture {
        let root = URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().appendingPathComponent("td-fin31-lease-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("codex")
        try Data(Self.codex.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let observed = Observed(), manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in })
        let service = BackendHOSTChats(manager: manager, directory: root.appendingPathComponent("session-chats"),
            modelCatalogue: { .object([]) }, metadataChanged: { observed.ready($0) })
        let paths = try BackendHOSTPaths(dataDirectory: root); _ = try paths.secret(create: true)
        let server = try BackendHOSTServer(paths: paths, hostVersion: "fin31-fixture", manager: manager,
            launch: { _ in throw BackendHOSTFailure.unavailable }, snapshot: { manager.chatHostSnapshot($0) }, onIdle: {},
            resource: { try await service.invoke($0, payload: $1) }, chatUpdates: { try await service.subscribe() })
        addTeardownBlock { server.stopListening() }
        observed.connect(server)
        let client = try BackendHOSTClient(paths: paths)
        addTeardownBlock { client.detach() }
        let relayServer = try BackendHOSTAppRelayServer(paths: paths, host: server.hello)
        let mcp = try BackendHOSTMCPPersistence(server: BackendNativeMCPServer(), relay: relayServer, userData: root, sessionsDrained: { true })
        addTeardownBlock {
            _ = try await service.invoke("chats.stopAll", payload: Data("{}".utf8))
            try await mcp.stopAfterSessionsDrained()
        }
        let spec = try BackendMCPTool(id: "browser.read", wireName: "browser_read", description: "Scratch read.",
            inputSchema: .object([.init("type", .string("object")), .init("properties", .object([]))]), tier: .read)
        try await mcp.installTools([spec]); _ = try await mcp.start()
        let prepared = try await mcp.prepareOrdinary(restricting: ["browser.read"], deniedTools: [])
        let lease = try XCTUnwrap(prepared)
        await service.setProcessBinding { id, _ in try await mcp.bindPrepared(lease.id, sessionID: id, machineID: "") }
        let core = try BackendDeckCoreSecurityControl(log: .init(directory: root.appendingPathComponent("logs")), consent: .init(ask: { _ in false }))
        let inspector = BackendToolUseRestrictions(subject: { context in
            let caller = try await BackendToolUseRestrictions.authenticatedSessionCaller(context, endpoint: nil)
            return try BackendToolUseRestrictions.resolve(caller: caller,
                live: manager.list().first(where: { $0.id == caller.sessionID }), task: nil,
                namedProfile: context.relaySessionProof?.agentProfileID, lead: false)
        }, profile: { id in .object([.init("id", .string(id))]) })
        await core.setToolUseInspector { context, tool, args, expected in
            try await inspector.inspect(context, tool: tool, arguments: args, expected: expected)
        }
        try await core.register([.init(tool: spec, summary: { _, _ in "Scratch read" }, run: { _, _ in .init(value: .string("accepted")) })])
        let relay = BackendHOSTSessionToolRelay(core: core, currentAdoption: { call in
            let fresh = try await Task.detached { try client.snapshot(call.context.sessionID) }.value
            guard let fresh else { throw BackendHOSTFailure.authentication }
            let snapshot = observed.snapshot(or: fresh)
            guard BackendHOSTSessionToolRelay.matchesCurrentSession(snapshot,
                current: client.cachedSessions().first(where: { $0.id == call.context.sessionID }), pid: client.cachedPID(call.context.sessionID)) else {
                throw BackendHOSTFailure.authentication
            }
            observed.note(call.context)
            return .init(snapshot: snapshot, currentTools: call.context.allowedTools,
                currentTiers: call.context.allowedTiers, originalSessionLimits: .missing)
        })
        let tools = try BackendHOSTAppRelayClient(paths: paths, host: server.hello, handler: { try await relay.invoke($0) })
        addTeardownBlock { tools.detach() }
        var input = BackendCreateSessionInput(cwd: root.path, provider: "codex")
        input.chat = true; input.agentProfileID = "scratch-seat"
        let spawn = BackendSpawnSpec(provider: "codex", command: executable.path, args: ["-m", "gpt-6.1-sol"], path: "/usr/bin:/bin", tabKey: "scratch-chat")
        let session = try client.create(try .init(id: UUID().uuidString.lowercased(), input: input, spawn: spawn, inheritedEnvironment: [:],
            context: .init(rememberTab: false, fromAI: true)))   // the launch facts the app always sends; without them the relay refuses
        let attached = expectation(description: "authenticated session facts attached")
        try client.attach(factsOnly: true, onSnapshot: { observed.receive($0) }, onEvent: { _ in }, onReady: { attached.fulfill() }, onDisconnect: {})
        await fulfillment(of: [attached], timeout: 5)
        let frontend = BackendHOSTChatClient(client: client)
        addTeardownBlock { frontend.detach() }
        try await frontend.attach(changed: { _, _ in })
        let fixture = Fixture(root: root, manager: manager, service: service, server: server, client: client, frontend: frontend,
            mcp: mcp, lease: lease, tools: tools, session: session, observed: observed)
        return fixture
    }

    private func send(_ f: Fixture) async throws {
        _ = try await f.frontend.call("say", id: f.session.id, fields: [.init("text", .string("Scratch message"))])
        let turn = try await f.frontend.waitForTurn(f.session.id, timeout: .seconds(5))
        XCTAssertEqual(turn.state, .done(answer: "Scratch complete"))
    }
    private func restart(_ f: Fixture, patch: NativeRPCValue) async throws -> BackendHOSTProtocol.Snapshot {
        let previous = try XCTUnwrap(try f.client.snapshot(f.session.id))
        let renewed = expectation(description: "own restart publishes the new provider identity")
        f.observed.expectRestart(from: try XCTUnwrap(previous.pid), receipt: renewed)
        _ = try await f.frontend.call("options", id: f.session.id, fields: [.init("patch", patch)])
        try await send(f)
        await fulfillment(of: [renewed], timeout: 5)
        let current = try XCTUnwrap(try f.client.snapshot(f.session.id))
        XCTAssertNotEqual(current.pid, previous.pid)
        return current
    }
    private func tool(_ f: Fixture) async throws -> NativeRPCValue {
        let endpoint = try XCTUnwrap(BackendSessionAppTools.endpoint(leaseArguments: f.lease.arguments))
        var request = URLRequest(url: try XCTUnwrap(URL(string: endpoint.url))); request.httpMethod = "POST"
        request.setValue("Bearer " + endpoint.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try NativeRPCValue.object([.init("jsonrpc", .string("2.0")), .init("id", .number(1)),
            .init("method", .string("tools/call")), .init("params", .object([.init("name", .string("browser_read")), .init("arguments", .object([]))]))]).encodedJSON()
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return try NativeRPCValue.parseJSON(data)
    }

    func testOptionsBeforeFirstMessageKeepToolsWhenUnsavedThreadIsReplaced() async throws {
        let f = try await fixture(), before = try XCTUnwrap(try f.client.snapshot(f.session.id))
        let after = try await restart(f, patch: .object([.init("model", .string("gpt-6.1-sol")), .init("effort", .string("high"))]))
        XCTAssertNotEqual(before.session.agentSessionId, after.session.agentSessionId)
        let reply = try await tool(f)
        XCTAssertEqual(reply["result"]["isError"].bool, false)
    }
    func testOptionsLaterKeepToolsWhenTheSavedThreadResumes() async throws {
        let f = try await fixture()
        try await send(f)
        let before = try XCTUnwrap(try f.client.snapshot(f.session.id))
        let after = try await restart(f, patch: .object([.init("effort", .string("high"))]))
        XCTAssertEqual(after.session.agentSessionId, before.session.agentSessionId)
        let reply = try await tool(f)
        XCTAssertEqual(reply["result"]["isError"].bool, false)
    }
    func testOldProviderIdentityAfterOwnRestartIsStillRefused() async throws {
        let f = try await fixture(), before = try XCTUnwrap(try f.client.snapshot(f.session.id))
        _ = try await restart(f, patch: .object([.init("effort", .string("high"))]))
        f.observed.useEarlier(before)
        let refused = try await tool(f)
        XCTAssertEqual(refused["result"]["isError"].bool, true)
        XCTAssertTrue(f.observed.contexts.isEmpty)
        f.observed.useEarlier(nil)
        let accepted = try await tool(f)
        XCTAssertEqual(accepted["result"]["isError"].bool, false)
    }
    func testAnotherSessionCannotUseThisTokenToAdoptItsOwnIdentity() async throws {
        let f = try await fixture()
        var foreign = try XCTUnwrap(try f.client.snapshot(f.session.id))
        foreign.session = BackendSessionMeta(id: UUID().uuidString.lowercased(), input: try XCTUnwrap(foreign.input),
            spawn: .init(provider: "codex", command: "scratch", args: [], path: "/usr/bin:/bin"))
        do {
            try await f.mcp.bindPrepared(f.lease.id, sessionID: foreign.session.id, machineID: "")
            XCTFail("A claimed token must not move to another session.")
        } catch { }
        f.observed.useEarlier(foreign)
        let reply = try await tool(f) // The original real token still authenticates only the original session.
        XCTAssertEqual(reply["result"]["isError"].bool, true)
        XCTAssertTrue(f.observed.contexts.isEmpty)
    }
    func testRenewalKeepsTheOriginalGrantAndSeat() async throws {
        let f = try await fixture()
        let before = try XCTUnwrap(try f.client.snapshot(f.session.id))
        let first = try await tool(f); XCTAssertEqual(first["result"]["isError"].bool, false)
        let configuration = try Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(f.lease.arguments.last)))
        let after = try await restart(f, patch: .object([.init("effort", .string("high"))]))
        let second = try await tool(f); XCTAssertEqual(second["result"]["isError"].bool, false)
        let original = try XCTUnwrap(f.observed.contexts.first), renewed = try XCTUnwrap(f.observed.contexts.last)
        XCTAssertEqual(renewed.allowedTools, original.allowedTools)
        XCTAssertEqual(renewed.allowedTiers, original.allowedTiers)
        XCTAssertEqual(renewed.projectRoot, original.projectRoot)
        XCTAssertEqual(renewed.sessionID, original.sessionID)
        XCTAssertEqual(after.input?.agentProfileID, before.input?.agentProfileID)
        XCTAssertEqual(after.input?.agentProfileID, "scratch-seat")
        XCTAssertTrue(try Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(f.lease.arguments.last))) == configuration)
        let projection = await f.mcp.projection()
        XCTAssertEqual(projection.callerCount, 1); XCTAssertEqual(projection.leaseCount, 1)
    }

    /// Rewind on a chat an older session host keeps: its AI is started here BEFORE the chat is in this app's list.
    func testAChatMovedOffAnOlderHostStartsBeforeItIsListed() async throws {
        let root = URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().appendingPathComponent("td-fin31-move-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("codex")
        try Data(Self.codex.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try Data(root.path.utf8).write(to: root.appendingPathComponent("thread-cwd"))
        let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in }), journal = root.appendingPathComponent("session-chats")
        let service = BackendHOSTChats(manager: manager, directory: journal, modelCatalogue: { .object([]) })
        let paths = try BackendHOSTPaths(dataDirectory: root); _ = try paths.secret(create: true)
        let server = try BackendHOSTServer(paths: paths, hostVersion: "fin31-earlier-host", manager: manager,
            launch: { _ in throw BackendHOSTFailure.unavailable }, snapshot: { manager.chatHostSnapshot($0) }, onIdle: {},
            resource: { method, payload in
                let bytes = try await service.invoke(method, payload: payload)
                guard method == "chats.read" else { return bytes }
                // An older host never offered these; that is how the app knows the chat has to move.
                return try NativeRPCValue.parseJSON(bytes).setting("messageActions", .null).encodedJSON()
            }, chatUpdates: { try await service.subscribe() })
        addTeardownBlock { server.stopListening() }
        let client = try BackendHOSTClient(paths: paths)
        addTeardownBlock { client.detach() }
        let app = BackendSessionChats(manager: manager, directory: journal, publish: { _, _ in }, modelCatalogue: { .object([]) })
        addTeardownBlock {
            await app.endAllForQuit()
            _ = try? await service.invoke("chats.stopAll", payload: Data("{}".utf8))
            manager.killAll()
        }
        let account = BackendAccountIdentity(id: "scratch-login", name: "Scratch")
        var input = BackendCreateSessionInput(cwd: root.path, provider: "codex"); input.chat = true
        let spawn = BackendSpawnSpec(provider: "codex", command: executable.path, args: ["-m", "gpt-6.1-sol"], path: "/usr/bin:/bin",
            profile: account, tabKey: "scratch-move")
        let meta = try client.create(try .init(id: UUID().uuidString.lowercased(), input: input, spawn: spawn, inheritedEnvironment: [:]))
        for (index, text) in ["Keep this", "Drop this"].enumerated() {
            let request = try NativeRPCValue.object([.init("id", .string(meta.id)), .init("text", .string(text)),
                .init("clientMessageId", .string(UUID().uuidString))]).encodedJSON()
            _ = try await service.invoke("chats.say", payload: request)
            let deadline = ContinuousClock.now + .seconds(10)
            while true {
                let now = try NativeRPCValue.parseJSON(await service.invoke("chats.read", payload: request))
                let ended = (now["events"].elements ?? []).filter { $0["kind"].string == "completed" }.count
                if now["busy"].bool != true, ended > index { break }
                guard ContinuousClock.now < deadline else { return XCTFail("the scratch AI did not answer") }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await app.useHost(client)
        let first = input
        await app.setEarlierEngineMove { id in
            let request = try NativeRPCValue.object([.init("id", .string(id))]).encodedJSON()
            let conversation = try NativeRPCValue.parseJSON(await service.invoke("chats.read", payload: request))["providerConversationId"]
                .requireString("scratch conversation", nonempty: true)
            var resume = first; resume.resume = true; resume.resumeConversationId = conversation; resume.replaces = id
            _ = try await app.moveEarlierChat(id, input: resume, spawn: .init(provider: spawn.provider, command: spawn.command, args: spawn.args,
                path: spawn.path, profile: account, agentSessionId: conversation, resumed: true, tabKey: spawn.tabKey))
        }
        func messages(_ value: NativeRPCValue) -> [NativeRPCValue] {
            (value["events"].elements ?? []).filter { ["user", "message"].contains($0["kind"].string ?? "") }
        }
        let before = messages(try await app.read(meta.id, cursor: 0, limit: 500))
        XCTAssertEqual(before.count, 4)
        let second = try XCTUnwrap(before.last { $0["kind"].string == "user" }?["sequence"].number)
        _ = try await app.rewind(meta.id, sequence: Int(second))
        let kept = messages(try await app.read(meta.id, cursor: 0, limit: 500))
        XCTAssertEqual(kept.map { $0["value"]["text"].string }, ["Keep this", "Scratch complete"])
        XCTAssertEqual(manager.list().filter { $0.id == meta.id && $0.exitCode == nil }.count, 1, "it is listed once its AI runs here")
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.appendingPathComponent("scratch-move/new-engine/active").path))
    }
}
