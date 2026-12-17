import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite
struct ReleaseAccessGrantTests {
    private static let folder = "/fixture/lark/quartz"
    private static let app = "Lark Connector"

    @Test func savedKeyKeepsTasksOffAndRefusesEveryTaskRoute() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = BackendDeckCoreSecurityAccessKeys(directory: root)
        let made = try await keys.create(.object([.init("name", .string(Self.app)), .init("level", .string("full")),
            .init("askFirst", .bool(true)), .init("folders", .array([.string(Self.folder)]))]))
        let id = try #require(made["view"]["id"].string)
        let url = root.appendingPathComponent(BackendDeckCoreSecurityAccessKeys.fileName)
        var disk = try NativeRPCValue.parseJSON(Data(contentsOf: url))
        let row = try #require(disk["keys"].elements?.first)
        disk = disk.setting("keys", .array([row.removing("compact")]))
        let bytes = try disk.encodedJSON()
        try bytes.write(to: url)

        let reopened = BackendDeckCoreSecurityAccessKeys(directory: root)
        let matched = try #require(await reopened.match(made["key"].string))
        #expect(matched["id"] == .string(id))
        #expect(matched["grantedScopes"] == .array([.string("look"), .string("work"), .string("full")]))
        let old = await reopened.caller(id: id, nameAtArrival: Self.app)
        #expect(!old.tasks && old.askFirst == true && old.isFullControlKey && !old.standsInForHoot)
        #expect(old.folders == [Self.folder])
        _ = try await reopened.setCompact(id: id, on: .bool(false))
        #expect(try Data(contentsOf: url) == bytes)

        let routes = BackendTaskMCPHandlers.operations.keys.sorted()
        #expect(routes.contains("tasks.get") && routes.contains("tasks.local") && routes.contains("crm.task"))
        let policies = try routes.map { id in
            let tool = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"),
                description: "Fixture task route", inputSchema: .object([.init("type", .string("object"))]), tier: .read)
            return BackendDeckCoreSecurityToolPolicy(tool: tool, summary: { _, _ in "Read fixture" }, run: { _, _ in
                Issue.record("A task handler was reached with Your tasks off")
                return .init(value: .bool(true))
            })
        }
        let describe = try BackendDeckCoreCatalogueDescribe.tools(catalogue: { [] })
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: root),
            consent: .init(ask: { _ in Issue.record("A refused key prompted"); return false }), policies: policies + describe.policies)
        for tool in policies.map(\.tool) {
            let result = await control.call(name: tool.wireName, arguments: .object([]), options: .init(caller: old))
            #expect(!result.ok, "\(tool.wireName)")
            let viaRunner = await control.call(name: "tools_run",
                arguments: .object([.init("name", .string(tool.wireName)), .init("arguments", .object([]))]), options: .init(caller: old))
            #expect(!viaRunner.ok, "\(tool.wireName) through tools_run")
        }
    }

    @Test func changingARestrictedKeyKeepsItsFolderAndProfileRules() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = BackendDeckCoreSecurityAccessKeys(directory: root)
        let made = try await keys.create(.object([.init("name", .string(Self.app)), .init("level", .string("full")),
            .init("folders", .array([.string(Self.folder)]))]))
        let id = try #require(made["view"]["id"].string)
        _ = try await keys.setTasks(id: id, on: .bool(true))
        let old = await keys.caller(id: id, nameAtArrival: Self.app)
        let profile: NativeRPCValue = .object([.init("do", .string("save")), .init("agent", .object([.init("name", .string("Quartz Reviewer"))]))])
        #expect(old.tasks && old.askFirst == true && !old.standsInForHoot)
        #expect(!BackendTAGProfileConsent.honorsStandingKey(tool: "tasks.agents", arguments: profile, caller: old))
        #expect(BackendTAGProjectGrant.permits(Self.folder + "/notes", caller: old, openProjects: [], allowedFolders: []))
        #expect(!BackendTAGProjectGrant.permits(Self.folder + "-extra", caller: old, openProjects: [], allowedFolders: []))
        _ = try await keys.setAskFirst(id: id, askFirst: .bool(false))
        let standing = await BackendDeckCoreSecurityAccessKeys(directory: root).caller(id: id, nameAtArrival: Self.app)
        #expect(BackendTAGProfileConsent.honorsStandingKey(tool: "tasks.agents", arguments: profile, caller: standing))
        #expect(!standing.standsInForHoot)
        _ = try await keys.setTasks(id: id, on: .bool(false))
        let disabled = await BackendDeckCoreSecurityAccessKeys(directory: root).caller(id: id, nameAtArrival: Self.app)
        #expect(!disabled.tasks)
    }

    @Test func agentDoorRetainsTheReleaseKeyViewAndStandingAuthority() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = BackendDeckCoreSecurityAccessKeys(directory: root, now: { 42 })
        let channels = BackendDeckCoreEventsAIApps(keys: keys, port: { nil }, folders: { [] })
        let registry = NativeChannelRegistry()
        let subscription = try await channels.register(in: registry, ownerID: "fixture",
            isApprover: { $0.caller == .nativeApp && $0.ownerID == "fixture" })
        defer { subscription.cancel() }
        let context = NativeRPCContext(caller: .nativeApp, ownerID: "fixture")
        let input: NativeRPCValue = .object([.init("name", .string(Self.app)), .init("level", .string("full")),
            .init("askFirst", .bool(false)), .init("folders", .null), .init("agentDoor", .bool(true))])
        let made = try await registry.invoke("ai-apps:create", context: context, arguments: [input])
        let id = try #require(made["id"].string)
        let enabled = try await registry.invoke("ai-apps:tasks", context: context, arguments: [.string(id), .bool(true)])
        let view = try #require(enabled["state"]["keys"].elements?.first)
        // The 9ade543f4 view after the door sets tasks, with the random ID and clock normalized.
        let baseline = try NativeRPCValue.parseJSON(Data(#"{"id":"fixture","name":"Lark Connector","level":"full","askFirst":false,"folders":null,"tasks":true,"createdAt":42,"compact":true,"lastUsedAt":null,"lastApp":null,"lastVia":null,"notify":{"mode":"wait","url":null,"hasSecret":false},"crmOnly":false,"grantedScopes":["look","work","full","tasks"]}"#.utf8))
        #expect(try view.setting("id", .string("fixture")).encodedJSON() == baseline.encodedJSON())
        let reopened = BackendDeckCoreSecurityAccessKeys(directory: root)
        let connection = await reopened.caller(id: id, nameAtArrival: Self.app)
        #expect(connection.kind == .key && connection.keyID == id && connection.keyName == Self.app)
        #expect(connection.tiers == [.read, .act, .alter] && connection.folders == nil)
        #expect(connection.tasks && connection.askFirst == false && connection.standsInForHoot && connection.compactList)
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: root),
            consent: .init(ask: { _ in Issue.record("The agent door must retain standing approval"); return false }),
            policies: [try Self.ownerPolicy()])
        let result = await control.call(name: "hoot_fixture", arguments: .object([]), options: .init(caller: connection))
        #expect(result.ok)
        #expect(try result.value.encodedJSON() == Data(#"{"accepted":true}"#.utf8))
        #expect(result.row["confirmed"]["by"] == .string("standing:key:" + id))
    }

    @Test func ownerConfirmsOnlyTheExactLiveUnrestrictedKeyAndKeepsItsCredential() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = BackendDeckCoreSecurityAccessKeys(directory: root, now: { 42 })
        let keyFile = root.appendingPathComponent(BackendDeckCoreSecurityAccessKeys.fileName)
        let registry = NativeChannelRegistry()
        let owner = NativeRPCContext(caller: .nativeApp, ownerID: "fixture-owner")
        let channels = BackendDeckCoreEventsAIApps(keys: keys, port: { nil }, folders: { [] })
        let subscription = try await channels.register(in: registry, ownerID: "fixture",
            isApprover: { $0.caller == .nativeApp && $0.ownerID == "fixture-owner" })
        defer { subscription.cancel() }
        let hoot = BackendDeckCoreSecurityCaller(kind: .local, tiers: [.read, .act, .alter], sessionID: "fixture-assistant")
        let input: NativeRPCValue = .object([.init("name", .string(Self.app)), .init("level", .string("full")), .init("askFirst", .bool(false))])
        let made = try await keys.create(input)
        let id = try #require(made["view"]["id"].string)
        _ = try await keys.setTasks(id: id, on: .bool(true))
        func request(_ id: String) -> NativeRPCValue { .object([.init("id", .string(id)), .init("agentDoor", .bool(true))]) }
        let args = request(id)
        let channel = "ai-apps:confirm-agent-door"
        func confirm(_ args: NativeRPCValue, on registry: NativeChannelRegistry, with caller: BackendDeckCoreSecurityCaller) async throws -> NativeRPCValue {
            try await BackendConnectedAgentKeyPolicy.confirmAgentDoor(caller: caller, request: args, cancellation: .init()) {
                try await registry.invoke(channel, context: owner, arguments: [args])
            }
        }
        let before = try Data(contentsOf: keyFile)
        let callers = [BackendDeckCoreSecurityCaller.local,
                       .init(kind: .session, tiers: hoot.tiers, sessionID: "fixture-assistant"),
                       .init(kind: .remote, tiers: hoot.tiers, sessionID: "fixture-assistant"),
                       ReleaseDoorCatalogueTests.key(door: false), ReleaseDoorCatalogueTests.key(door: true)]
        for caller in callers {
            await #expect(throws: NativeRPCError.self) { try await confirm(args, on: registry, with: caller) }
        }
        #expect(try await registry.invoke(channel, context: owner, arguments: [args])["ok"] == .bool(false))
        await #expect(throws: NativeRPCError.self) { try await confirm(args.setting("name", .string("Changed")), on: registry, with: hoot) }
        await #expect(throws: NativeRPCError.self) { try await confirm(args.setting("agentDoor", .bool(false)), on: registry, with: hoot) }
        #expect(try await confirm(request("absent"), on: registry, with: hoot)["ok"] == .bool(false))
        #expect(try Data(contentsOf: keyFile) == before)
        for restricted in [input.setting("level", .string("work")), input.setting("askFirst", .bool(true)),
                           input.setting("folders", .array([.string(Self.folder)])), input.setting("crmOnly", .bool(true))] {
            let other = try await keys.create(restricted)
            let otherID = try #require(other["view"]["id"].string)
            if restricted["crmOnly"].bool != true { _ = try await keys.setTasks(id: otherID, on: .bool(true)) }
            #expect(try await confirm(request(otherID), on: registry, with: hoot)["ok"] == .bool(false))
            let records = try NativeRPCValue.parseJSON(Data(contentsOf: keyFile))["keys"].elements
            #expect(records?.first { $0["id"].string == otherID }?["agentDoor"] == .missing)
        }
        let failed = root.appendingPathComponent("write-failure")
        try FileManager.default.moveItem(at: keyFile, to: failed)
        try FileManager.default.createDirectory(at: keyFile, withIntermediateDirectories: false)
        #expect(try await confirm(args, on: registry, with: hoot)["ok"] == .bool(false))
        #expect(!keys.permitsLeadDelivery(id: id))
        try FileManager.default.removeItem(at: keyFile)
        try FileManager.default.moveItem(at: failed, to: keyFile)

        let oldDisk = try NativeRPCValue.parseJSON(Data(contentsOf: keyFile))
        let oldRows = try #require(oldDisk["keys"].elements)
        let row = try #require(oldRows.first { $0["id"].string == id })
        let ambiguousRoot = root.appendingPathComponent("duplicate")
        try FileManager.default.createDirectory(at: ambiguousRoot, withIntermediateDirectories: false)
        let ambiguous = BackendDeckCoreSecurityAccessKeys(directory: ambiguousRoot)
        try oldDisk.setting("keys", .array(oldRows + [row])).encodedJSON().write(to: ambiguousRoot.appendingPathComponent(BackendDeckCoreSecurityAccessKeys.fileName))
        let rejected = try await BackendConnectedAgentKeyPolicy.confirmAgentDoor(caller: hoot, request: args, cancellation: .init()) {
            do { _ = try await ambiguous.confirmAgentDoor(args); return .bool(false) }
            catch { return .bool(true) }
        }
        #expect(rejected == .bool(true))
        #expect(!ambiguous.permitsLeadDelivery(id: id))

        #expect(try await confirm(args, on: registry, with: hoot)["changed"] == .array([.string("agentDoor")]))
        #expect(try await confirm(args, on: registry, with: hoot)["changed"] == .array([]))
        let disk = try NativeRPCValue.parseJSON(Data(contentsOf: keyFile))
        #expect(disk["keys"].elements == oldRows.map { $0["id"].string == id ? $0.setting("agentDoor", .bool(true)) : $0 })
        let reopened = BackendDeckCoreSecurityAccessKeys(directory: root)
        #expect(await reopened.match(made["key"].string)?["id"] == .string(id))
        #expect((await reopened.caller(id: id, nameAtArrival: Self.app)).standsInForHoot)
    }

    private static func ownerPolicy() throws -> BackendDeckCoreSecurityToolPolicy {
        let tool = try BackendMCPTool(id: "hoot.fixture", wireName: "hoot_fixture", description: "Fixture owner route",
            inputSchema: .object([.init("type", .string("object"))]), tier: .alter)
        return .init(tool: tool, audience: "copilot", summary: { _, _ in "Change fixture" },
            run: { _, _ in .init(value: .object([.init("accepted", .bool(true))])) })
    }
}
