import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

private struct NewerToolsCipher: BackendAccountVaultCipher {
    func available() -> Bool { true }
    func prepareForWrites(existingVault: Bool) throws {}
    func encrypt(_ text: String, existingVault: Bool) throws -> Data { Data(text.utf8.map { $0 ^ 0xa5 }) }
    func decrypt(_ blob: Data) throws -> String { String(decoding: blob.map { $0 ^ 0xa5 }, as: UTF8.self) }
}

/// 26 Dec 2026: a session on this Mac is started by the session helper, which writes the session's grant from the names
/// it was built with. These go through the real relay, the real gate (with the tools' real arguments) and the real
/// tools_describe, with the grant that a helper from before devices_steps, devices_log and devices_set writes. No
/// device is touched.
final class SessionNewerDeviceToolsTests: XCTestCase, @unchecked Sendable {
    private typealias V = NativeRPCValue
    private typealias Run = @Sendable (BackendMCPTool, V, BackendDeckCoreSecurityCallContext) async throws -> V
    private static let newer = ["devices.steps", "devices.log", "devices.set"]
    private static let deck = "mcp__deck-control__"
    private static func both(_ ids: [String]) -> Set<String> { Set(ids.flatMap { [$0, $0.replacingOccurrences(of: ".", with: "_")] }) }
    private static let oldGrant = BackendOrdinarySessionToolGrant.names.subtracting(both(newer))
    private actor Ran {
        private(set) var tools: [String] = []
        func note(_ tool: String) { tools.append(tool) }
    }

    /// `rules`: the detailed tool rules of the agent the session runs.
    private func core(_ ran: Ran, rules: V? = nil, run: Run? = nil) async throws -> BackendDeckCoreSecurityControl {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("td-newer-tools-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: root), consent: .init(ask: { _ in false }))
        var policies: [BackendDeckCoreSecurityToolPolicy] = [], metadata: [BackendDeckCoreCatalogueMetadata] = []
        for row in try BackendDeckToolsMachinesCatalogue.rows() where (row["id"].string ?? "").hasPrefix("devices.") {
            let spec = try BackendDeckCoreTestPortSessionsDeviceFixtureSupport.spec(try XCTUnwrap(row["id"].string))
            metadata.append(.init(tool: spec, title: row["title"].string ?? "", index: row["index"].string))
            policies.append(.init(tool: spec, summary: { _, _ in spec.id }, run: { args, context in
                let value = try await run?(spec, args, context) ?? .string("done")
                await ran.note(spec.id)
                return .init(value: value)
            }))
        }
        let listed = metadata
        policies += try BackendDeckCoreCatalogueDescribe.tools(catalogue: { listed }).policies
        try await control.register(policies)
        let row = V.object([.init("id", .string("agent")), .init("toolUseRestrictions", rules ?? .null)])
        let inspector = BackendToolUseRestrictions(subject: { _ in .init(stamp: "fixture", profileID: "agent") }, profile: { _ in row })
        await control.setToolUseInspector { context, tool, args, expected in try await inspector.inspect(context, tool: tool, arguments: args, expected: expected) }
        return control
    }
    private func ask(_ control: BackendDeckCoreSecurityControl, _ tool: String, _ arguments: V, granted: Set<String> = oldGrant,
                     tiers: Set<BackendMCPTier> = [.read, .act, .alter], allowed: [String]? = nil, denied: [String]? = nil,
                     rules: BackendLaunchedToolRules = .plain) async throws -> BackendMCPToolReply {
        var input = BackendCreateSessionInput(cwd: "/fixture", provider: "claude")
        input.allowedTools = allowed; input.deniedTools = denied
        let meta = BackendSessionMeta(id: "s1", input: input, spawn: .init(provider: "claude", command: "fixture", args: [], path: "/fixture"))
        let snapshot = BackendHOSTProtocol.Snapshot(sequence: 0, session: meta, pid: 1234, replay: "", screen: nil, scrollbackText: nil,
            status: .idle, input: input, scope: .init(.init(rememberTab: false, fromAI: true)))
        let relay = BackendHOSTSessionToolRelay(core: control, currentAdoption: { _ in
            .init(snapshot: snapshot, currentTools: granted, currentTiers: tiers, originalSessionLimits: .missing, toolRules: rules)
        })
        return try await relay.invoke(.init(id: UUID(), toolID: tool, wireName: tool.replacingOccurrences(of: ".", with: "_"), tier: .read,
            context: .init(sessionID: "s1", machineID: "", projectRoot: nil, attended: true, allowedTools: granted,
                           allowedTiers: tiers, cancellation: .init()), taskProject: nil, arguments: arguments))
    }
    private func object(_ fields: [String: V]) -> V { BackendDeckToolsMachinesPortObject(fields) }
    private func arguments(_ wire: String, device: Bool = true) -> V {
        var args = object([:])
        if wire == "devices_steps" {
            args = object(["steps": .array([object(["do": .string("tap"), "x": .number(0.5), "y": .number(0.5)])]), "answer": .string("none")])
        } else if wire == "devices_set" { args = object(["appearance": .string("dark")]) }
        return device ? args.setting("deviceId", .string("ios:AAAA-1111")) : args
    }
    private func run(_ wire: String, device: Bool = true) -> V {
        object(["name": .string(wire), "arguments": arguments(wire, device: device), "reason": .string("test")])
    }

    func testASessionOfAnOlderHelperIsOfferedTheThreeToolsAndMayCallThem() async throws {
        let ran = Ran(), control = try await core(ran)
        let wires = Self.newer.map { $0.replacingOccurrences(of: ".", with: "_") }
        let told = try await ask(control, "tools.describe", object(["tools": .array(wires.map(V.string))]))
        XCTAssertFalse(told.isError, "\(told)")
        XCTAssertEqual(told.structuredContent?["tools"].elements?.compactMap { $0["name"].string }, wires)
        let area = try await ask(control, "tools.describe", object(["area": .string("devices")]))
        let held = Set(area.structuredContent?["held"].elements?.compactMap { $0["name"].string } ?? [])
        XCTAssertTrue(held.isSuperset(of: wires + ["devices_tap", "devices_tree"]), "\(held)")
        XCTAssertFalse(held.contains("devices_shutdown"))
        for wire in wires {
            let reply = try await ask(control, "tools.run", run(wire))
            XCTAssertFalse(reply.isError, "\(wire): \(reply)")
        }
        let done = await ran.tools
        XCTAssertEqual(done, Self.newer)
    }
    func testWhatASessionMayNotUseStaysAway() async throws {
        let ran = Ran(), control = try await core(ran), deck = Self.deck
        let refused: [(String, Set<String>, [String]?, [String]?)] = [
            ("devices_shutdown", Self.oldGrant, nil, nil),                                   // never a session's
            ("devices_steps", Self.oldGrant, nil, [deck + "devices_steps"]),                 // denied by name
            ("devices_set", Self.oldGrant, [deck + "tools_run", deck + "devices_tap"], nil), // only these tools
            ("devices_log", Self.both(["tools.run", "sessions.list"]), nil, nil),            // no device tools at all
        ]
        for (wire, granted, allowed, denied) in refused {
            let reply = try await ask(control, "tools.run", run(wire), granted: granted, allowed: allowed, denied: denied)
            XCTAssertTrue(reply.isError, wire)
        }
        let done = await ran.tools
        XCTAssertEqual(done, [])
    }
    /// Without any one of the older tools whose work it does, a new tool is not added.
    func testEachOlderToolIsNeeded() async throws {
        let ran = Ran(), control = try await core(ran)
        let needed = ["devices_steps": ["tap", "type", "swipe", "button", "find", "tree", "screenshot"],
                      "devices_set": ["tap", "type", "open_app"], "devices_log": ["tree", "open_app"]]
        for (wire, older) in needed {
            for verb in older {
                let reply = try await ask(control, "tools.run", run(wire), granted: Self.oldGrant.subtracting(Self.both(["devices." + verb])))
                XCTAssertTrue(reply.isError, "\(wire) without \(verb)")
            }
        }
        let done = await ran.tools
        XCTAssertEqual(done, [])
    }
    /// Agent settings: the launch empties both lists in the input and the helper gets the narrowed list, in which a
    /// denial of a name it does not know leaves no trace. The rule comes from the saved settings.
    func testTheSavedRulesOfAgentSettingsCountAfterTheAddition() async throws {
        let ran = Ran(), control = try await core(ran), deck = Self.deck
        // Forbidden by name: the old helper's list is whole.
        let set = try await ask(control, "tools.run", run("devices_set"), rules: .settings(allowed: nil, denied: [deck + "devices_set"]))
        XCTAssertTrue(set.isError)
        let log = try await ask(control, "tools.run", run("devices_log"), rules: .settings(allowed: nil, denied: [deck + "devices_set"]))
        XCTAssertFalse(log.isError, "\(log)")
        // Only these tools, all that devices_set needs among them, as the helper narrowed them.
        let few = ["tools.run", "devices.tap", "devices.type", "devices.open_app"]
        let allowed = few.map { deck + $0.replacingOccurrences(of: ".", with: "_") }
        let other = try await ask(control, "tools.run", run("devices_set"), granted: Self.both(few), rules: .settings(allowed: allowed, denied: []))
        XCTAssertTrue(other.isError)
        let named = try await ask(control, "tools.run", run("devices_set"), granted: Self.both(few), rules: .settings(allowed: allowed + [deck + "devices_set"], denied: []))
        XCTAssertFalse(named.isError, "\(named)")
        // It cannot be told how the session was started: nothing is added, the older tools stay.
        let unknown = try await ask(control, "tools.run", run("devices_log"), rules: .unknown)
        XCTAssertTrue(unknown.isError)
        let tree = try await ask(control, "tools.run", run("devices_tree"), rules: .unknown)
        XCTAssertFalse(tree.isError, "\(tree)")
        let done = await ran.tools
        XCTAssertEqual(done, ["devices.log", "devices.set", "devices.tree"])
    }
    /// A helper that knows the three names itself: a refusal of a tool whose work one of them does holds it all the same.
    func testWithANewerHelperARefusedOlderToolStillHoldsTheNewOne() async throws {
        let ran = Ran(), control = try await core(ran), deck = Self.deck, whole = BackendOrdinarySessionToolGrant.names
        for denied in [deck + "devices_type", "devices.type"] {
            for (wire, fine) in [("devices_steps", false), ("devices_set", false), ("devices_log", true)] {
                let plain = try await ask(control, "tools.run", run(wire), granted: whole, denied: [denied])
                XCTAssertEqual(!plain.isError, fine, "\(wire) \(denied): \(plain)")
                let saved = try await ask(control, "tools.run", run(wire), granted: whole, rules: .settings(allowed: nil, denied: [denied]))
                XCTAssertEqual(!saved.isError, fine, "\(wire) \(denied): \(saved)")
            }
        }
        let free = try await ask(control, "tools.run", run("devices_steps"), granted: whole)
        XCTAssertFalse(free.isError, "\(free)")
    }
    func testTheRuleIsReadFromTheSettingsSavedAtLaunch() async throws {
        let choices = BackendAGSSessionChoices(persistence: try .init(directory: FileManager.default.temporaryDirectory, ownership: .memory), cipher: NewerToolsCipher())
        let locked = await BackendLaunchedToolRules.saved(tabKey: "tab-a", choices: choices)
        XCTAssertEqual(locked, .unknown, "settings that cannot be read")
        try await choices.start()
        try await choices.save(tabKey: "tab-a", settings: .init(allowedTools: ["Read"], deniedTools: ["Bash"]))
        let found = await BackendLaunchedToolRules.saved(tabKey: "tab-a", choices: choices)
        XCTAssertEqual(found, .settings(allowed: ["Read"], denied: ["Bash"]))
        let plain = await BackendLaunchedToolRules.saved(tabKey: "tab-b", choices: choices)
        XCTAssertEqual(plain, .plain, "a launch with settings and a tab always saves them")
        let noTab = await BackendLaunchedToolRules.saved(tabKey: nil, choices: choices)
        XCTAssertEqual(noTab, .unknown)
        let noOwner = await BackendLaunchedToolRules.saved(tabKey: "tab-a", choices: nil)
        XCTAssertEqual(noOwner, .unknown)
    }
    /// An agent's detailed rule on an older tool holds the new tool that does the same work.
    func testARuleOnAnOlderToolHoldsTheNewOneUnlessItHasItsOwn() async throws {
        func rule(_ tool: String, _ cases: [V]) -> V {
            object(["service": .string("devices"), "tool": .string(tool), "cases": .array(cases.map { object(["arguments": $0]) })])
        }
        func rules(_ rows: [V]) -> V { object(["version": .number(1), "tools": .array(rows)]) }
        let ran = Ran()
        let typing = try await core(ran, rules: rules([rule("devices.type", [])]))
        for (wire, fine) in [("devices_steps", false), ("devices_set", false), ("devices_log", true), ("devices_tap", true)] {
            let args = wire == "devices_tap" ? object(["name": .string(wire), "arguments": object(["deviceId": .string("ios:AAAA-1111"), "x": .number(0.5), "y": .number(0.5)]), "reason": .string("test")]) : run(wire)
            let reply = try await ask(typing, "tools.run", args)
            XCTAssertEqual(!reply.isError, fine, "\(wire): \(reply)")
        }
        let own = try await core(ran, rules: rules([rule("devices.type", []), rule("devices.steps", [arguments("devices_steps")])]))
        let exact = try await ask(own, "tools.run", run("devices_steps"))
        XCTAssertFalse(exact.isError, "\(exact)")
        let more = try await ask(own, "tools.run", run("devices_steps", device: false))
        XCTAssertTrue(more.isError, "its own rule names other arguments")
        let done = await ran.tools
        XCTAssertEqual(done, ["devices.log", "devices.tap", "devices.steps"])
    }
    func testASessionThatMayOnlyLookGetsTheLogOnly() async throws {
        let ran = Ran(), control = try await core(ran)
        for (wire, fine) in [("devices_steps", false), ("devices_set", false), ("devices_log", true)] {
            let reply = try await ask(control, "tools.run", run(wire), tiers: [.read])
            XCTAssertEqual(!reply.isError, fine, "\(wire): \(reply)")
        }
        let done = await ran.tools
        XCTAssertEqual(done, ["devices.log"])
    }
    /// The addition is about sessions of the helper only: a key's own list is what it was, with and without the three.
    func testAKeyIsTreatedAsBefore() async throws {
        let ran = Ran(), control = try await core(ran)
        let key = BackendDeckCoreSecurityCaller(kind: .key, tiers: [.read, .act], keyID: "k1")
        let without = await control.call(name: "devices.steps", arguments: arguments("devices_steps"), options: .init(caller: key, granted: Self.oldGrant))
        XCTAssertFalse(without.ok)
        let with = await control.call(name: "devices.steps", arguments: arguments("devices_steps"), options: .init(caller: key, granted: nil))
        XCTAssertTrue(with.ok, with.error ?? "")
        let done = await ran.tools
        XCTAssertEqual(done, ["devices.steps"])
    }
    /// Through the real gate, which checks the arguments before the tool sees them.
    func testWithoutADeviceItIsTheSessionsOwnPhone() async throws {
        let service = BackendDeckToolsMachinesPortDevices(), phone = "ios:AAAA-1111"
        let attachments = BackendUIGSessionSimulatorAttachments(resolveLocalSession: { .init(sessionID: $0, incarnation: "first") })
        let handled: Run = { spec, args, context in
            let caller = context.caller.kind == .key ? BackendDeckToolsMachinesPortContext(.key, key: "k1") : BackendDeckToolsMachinesPortContext(.session, session: "s1")
            let rows = try BackendUIGSessionSimulatorMCP(service: service, attachments: attachments)
                .definitions(environment: BackendDeckToolsMachinesPortEnvironment(caller))
            let reply = try await XCTUnwrap(rows.first { $0.spec.id == spec.id }).handler(context.native, args)
            guard !reply.isError else { throw NativeRPCError(code: "refused", message: reply.content.first?["text"].string ?? "") }
            return reply.structuredContent ?? .null
        }
        let ran = Ran(), control = try await core(ran, run: handled)
        let none = try await ask(control, "tools.run", run("devices_steps", device: false))
        XCTAssertTrue(none.isError)
        XCTAssertTrue(none.content.first?["text"].string?.contains("devices_open_app") == true, "\(none)")
        _ = try await attachments.attach(sessionID: "s1", deviceID: phone, service: service)
        let done = try await ask(control, "tools.run", run("devices_steps", device: false))
        XCTAssertFalse(done.isError, "\(done)")
        let taps = await service.seen("tap")
        XCTAssertEqual(taps.first?.first, .string(phone))
        // An access key still names the device.
        for wire in ["devices_steps", "devices_log", "devices_set"] {
            let key = await control.call(name: wire, arguments: arguments(wire, device: false),
                options: .init(caller: .init(kind: .key, tiers: [.read, .act], keyID: "k1"), granted: nil))
            XCTAssertFalse(key.ok, wire)
            XCTAssertTrue(key.error?.contains("devices.list") == true, key.error ?? "")
        }
    }
}
