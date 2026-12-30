import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

final class BackendConnectedAgentKeyTests: XCTestCase {
    private func key(full: Bool = true, compact: Bool = false) -> BackendDeckCoreSecurityCaller {
        .init(kind: .key, tiers: full ? [.read, .act, .alter] : [.read, .act], keyID: "fixture-agent",
            keyName: "Lark Connector", askFirst: !full, tasks: full, compactList: compact, agentDoor: full)
    }
    private func spec(_ id: String, held: Bool = false, audience: String? = nil) throws -> BackendMCPTool {
        .init(tool: try .init(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"), description: "Fixture " + id,
            inputSchema: .object([.init("type", .string("object"))]), tier: .read),
            title: id, index: held ? "Held fixture" : nil, audience: audience, keyIndex: held ? "Held for keys" : nil)
    }
    func testFullKeyOpensHootAudienceTasksMemoryKnowledgeAndPluginsWithoutChangingIdentity() throws {
        let full = key(), work = key(full: false)
        XCTAssertTrue(full.standsInForHoot)
        XCTAssertTrue(full.tasks)
        XCTAssertEqual(full.kind, .key)
        XCTAssertEqual(full.keyID, "fixture-agent")
        XCTAssertNil(full.folders)
        let tool = try spec("hoot.send", audience: "copilot")
        XCTAssertTrue(tool.visible(to: nil, caller: full))
        XCTAssertFalse(tool.visible(to: nil, caller: work))
        let policy = BackendDeckCoreSecurityToolPolicy(tool: tool, audience: "copilot", summary: { _, _ in "Fixture" }, run: { _, _ in .init(value: .null) })
        XCTAssertTrue(policy.visible(to: nil, caller: full))
        XCTAssertFalse(policy.visible(to: nil, caller: work))
        for id in ["memory.search", "memory.read", "knowledge.search", "knowledge.get", "knowledge.record", "knowledge.supersede", "plugin.fixture"] {
            XCTAssertTrue(BackendCompositionClientsSecurityAuthority.roleAllows(id, caller: full), id)
            XCTAssertFalse(BackendCompositionClientsSecurityAuthority.roleAllows(id, caller: work), id)
        }
        XCTAssertFalse(BackendCompositionClientsSecurityAuthority.roleAllows("knowledge.note", caller: full), "Worker notes use the planner's knowledge_record route")
    }
    func testEveryKeyKeepsAccessChangesClosedWhileFullKeyCanReadAndConfigureHoot() {
        for caller in [key(), key(full: false)] {
            for id in ["ai_apps.create", "ai_apps.change", "ai_apps.revoke", "ai_apps.internet", "servers.access", "devices.sign_out"] {
                XCTAssertFalse(BackendConnectedAgentKeyPolicy.allowsAccessTool(id, caller: caller), id)
            }
            XCTAssertFalse(BackendINT2PhoneAccessMCP.allows(caller, tier: .alter))
            for setting in ["remote.enabled", "deckControl.enabled", "security.fixture"] {
                XCTAssertTrue(BackendDeckCoreCatalogueRules.isProtectedSetting(setting, for: caller), setting)
            }
        }
        for id in ["ai_apps.list", "plugins.manage", "app.debug_mode"] {
            XCTAssertTrue(BackendConnectedAgentKeyPolicy.allowsAccessTool(id, caller: key()), id)
            XCTAssertFalse(BackendConnectedAgentKeyPolicy.allowsAccessTool(id, caller: key(full: false)), id)
        }
        XCTAssertTrue(BackendINT2PhoneAccessMCP.allows(key(), tier: .read))
        for setting in ["hoot.permissionMode", "copilot.model", "whatsapp.enabled", "confine.enabled", "browser.persistSession", "advanced.debugMode"] {
            XCTAssertFalse(BackendDeckCoreCatalogueRules.isProtectedSetting(setting, for: key()), setting)
        }
    }
    func testCallerKeepsItsApprovalRule() {
        XCTAssertEqual(key().askFirst, false)
        XCTAssertEqual(key(full: false).askFirst, true)
        XCTAssertNil(BackendDeckCoreSecurityCaller(kind: .key, tiers: [.read]).askFirst)
        XCTAssertEqual(BackendDeckCoreSecurityCaller(kind: .local, tiers: [.read], askFirst: true).askFirst, true)
    }
    func testMessageAttributionUsesResolvedNameAndCannotInsertTerminalControlCharacters() {
        XCTAssertEqual(BackendConnectedAgentDelivery.message("Please check", caller: key()), "From Lark Connector (your connected agent): Please check")
        XCTAssertEqual(BackendConnectedAgentDelivery.message("Please check", caller: .local), "Please check")
        let malformed = BackendDeckCoreSecurityCaller(kind: .key, tiers: [.act], keyName: "Lark Connector\n\r\u{1b}\u{2028}")
        let text = BackendConnectedAgentDelivery.message("Please check", caller: malformed)
        XCTAssertEqual(text, "From Lark Connector (your connected agent): Please check")
        XCTAssertFalse(text.contains("\n"))
    }
    func testAppCallerProjectionCarriesOnlyAuthenticatedFullControlWithoutLosingKeyIdentity() {
        let full = BackendCompositionDeckToolsScope.appCaller(AgentDoorTestSupport.context(key()))
        let work = BackendCompositionDeckToolsScope.appCaller(AgentDoorTestSupport.context(key(full: false)))
        XCTAssertTrue(full.standsInForHoot); XCTAssertTrue(full.reachesLikeHoot)
        XCTAssertEqual(full.kind, .key); XCTAssertEqual(full.keyID, "fixture-agent"); XCTAssertEqual(full.keyName, "Lark Connector")
        XCTAssertFalse(work.standsInForHoot); XCTAssertFalse(work.reachesLikeHoot)
        XCTAssertTrue(BackendINT2PhoneAccessMCP.allows(full, tier: .read))
        XCTAssertFalse(BackendINT2PhoneAccessMCP.allows(full, tier: .alter))
        XCTAssertFalse(BackendINT2PhoneAccessMCP.allows(work, tier: .read))
        XCTAssertFalse(BackendDeckToolsAppCaller(kind: .key, keyID: "unproven").standsInForHoot)
        XCTAssertTrue(BackendDeckToolsAppCaller(kind: .local).reachesLikeHoot)
    }
    func testChatContextKeepsAuthenticatedIdentityOutsideEditableTextAndFitsTheKeptHostSchema() throws {
        let forged = NativeRPCValue.object([.init("source", .object([.init("kind", .string("owner")), .init("title", .string("Fixture Owner"))]))])
        let context = BackendConnectedAgentDelivery.context(forged, caller: key())
        XCTAssertEqual(context["source"]["kind"], .string("connected-agent:fixture-agent"))
        XCTAssertEqual(context["source"]["title"], .string("From Lark Connector (your connected agent):"))
        XCTAssertFalse(context.compact.contains("Fixture Owner"))
        XCTAssertEqual(try BackendHOOTSIMChatContext(wire: context).value["source"], context["source"])
        let appCaller = BackendDeckToolsAppCaller(kind: .key, keyName: "Lark Connector", keyID: "fixture-agent")
        XCTAssertEqual(BackendConnectedAgentDelivery.context(forged, caller: appCaller), context)
        let mentions = NativeRPCValue.array([.object([.init("id", .string("fixture-tool")), .init("kind", .string("tool")), .init("name", .string("Fixture tool"))])])
        let rich = BackendConnectedAgentDelivery.context(forged.setting("mentions", mentions), caller: key())
        XCTAssertEqual(rich["mentions"], mentions)
        XCTAssertEqual(rich["source"], context["source"])
        XCTAssertNoThrow(try BackendHOOTSIMChatContext(wire: rich))

        XCTAssertEqual(BackendConnectedAgentDelivery.message("Check", caller: appCaller), "From Lark Connector (your connected agent): Check")
        XCTAssertEqual(BackendConnectedAgentDelivery.context(forged, caller: BackendDeckCoreSecurityCaller.local), forged)
    }
    func testCompactKeyRunsUnlistedHootToolThroughTheSameSecurityGate() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("connected-agent-run-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tool = try spec("hoot.fixture", held: true, audience: "copilot")
        let calls = BackendDeckCoreSecurityTestBox<Int>(0)
        let target = BackendDeckCoreSecurityToolPolicy(tool: tool, audience: "copilot", summary: { _, _ in "Fixture" }, run: { _, context in
            calls.edit { $0 += 1 }
            return .init(value: .string(context.caller.keyName ?? ""))
        })
        let describe = try BackendDeckCoreCatalogueDescribe.tools(catalogue: { [tool] })
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: directory),
            consent: .init(ask: { _ in XCTFail("A key must not ask first"); return false }), policies: [target] + describe.policies)
        let args = NativeRPCValue.object([.init("name", .string("hoot_fixture")), .init("arguments", .object([]))])
        let full = await control.call(name: "tools_run", arguments: args, options: .init(caller: key(compact: true)))
        XCTAssertTrue(full.ok, full.error ?? "")
        XCTAssertEqual(full.value, .string("Lark Connector"))
        let work = await control.call(name: "tools_run", arguments: args, options: .init(caller: key(full: false, compact: true)))
        XCTAssertFalse(work.ok)
        XCTAssertEqual(calls.get(), 1)
    }
    func testKeyDoorKeepsBriefingPlainTextDirectAndThroughRunner() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("connected-agent-door-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let keys = BackendDeckCoreSecurityAccessKeys(directory: directory)
        let made = try await keys.create(.object([.init("name", .string("Fixture agent")), .init("level", .string("full")),
            .init("askFirst", .bool(false))]), agentDoor: true)
        _ = try await keys.setInternet(.bool(true))
        let door = BackendDeckCoreSecurityAccessKeyDoor(keys: keys)
        await door.activate()
        let tool = try spec("memory.briefing", held: true)
        let text = "Project briefing · Orchard\nMira is finishing the harvest.\nNext check: tomorrow"
        let target = BackendDeckCoreSecurityToolPolicy(tool: tool, summary: { _, _ in "Read briefing" }, run: { _, context in
            XCTAssertEqual(context.caller.kind, .key)
            XCTAssertEqual(context.caller.keyName, "Fixture agent")
            return .init(value: .string(text))
        })
        let describe = try BackendDeckCoreCatalogueDescribe.tools(catalogue: { [tool] })
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: directory.appendingPathComponent("log")),
            consent: .init(ask: { _ in XCTFail("A key must not ask first"); return false }), policies: [target] + describe.policies)
        let server = BackendDeckCoreSecurityServer(control: control, keys: door, ownPorts: .init(),
            listing: { _, caller, granted in try BackendDeckCoreCatalogueDescribe.wireListing(metadata: [tool] + describe.metadata, caller: caller, granted: granted) })
        let listed = try BackendDeckCoreCatalogueRegistry(metadata: [tool] + describe.metadata).listing(caller: key(compact: true))
        XCTAssertTrue(listed.contains { $0.id == "memory.briefing" && $0.index == nil })
        for name in ["memory_briefing", "tools_run"] {
            let args: NativeRPCValue = name == "tools_run" ? .object([.init("name", .string("memory_briefing")), .init("arguments", .object([]))]) : .object([])
            let body = NativeRPCValue.object([.init("jsonrpc", .string("2.0")), .init("id", .number(1)), .init("method", .string("tools/call")),
                .init("params", .object([.init("name", .string(name)), .init("arguments", args)]))])
            let response = await server.answerRelay(authorization: nil, pathKey: made["key"].string, userAgent: "Fixture", protocolVersion: nil,
                body: try body.encodedJSON(), cancellation: .init())
            XCTAssertEqual(response.status, 200)
            let result = try NativeRPCValue.parseJSON(response.body)["result"]
            XCTAssertNotEqual(result["isError"], .bool(true))
            XCTAssertEqual(result["content"].elements?.first?["text"].string, text)
        }
        await door.stop()
    }
    func testCompactListOverridesHeldMetadataSkipsMissingNamesAndDescribeReachesOtherTools() throws {
        let describe = try BackendDeckCoreCatalogueDescribe.tools(catalogue: { [] }).metadata
        let rows = try [spec("sessions.wait", held: true), spec("sessions.list"), spec("notifications.wait", held: true),
            spec("hoot.send", held: true, audience: "copilot"), spec("app.about")] + describe
        let registry = try BackendDeckCoreCatalogueRegistry(metadata: rows)
        let listing = try registry.listing(caller: key(compact: true))
        XCTAssertEqual(Set(listing.map(\.wireName)), ["sessions_wait", "sessions_list", "notifications_wait", "tools_describe", "tools_run", "tools_look"])
        XCTAssertFalse(listing.contains { $0.wireName == "lead_ask" })
        let result = try BackendDeckCoreCatalogueDescribe.answer(.object([.init("tools", .array([.string("hoot_send"), .string("app_about")]))]),
            catalogue: rows, granted: nil, caller: key(compact: true))
        XCTAssertEqual(result.value["tools"].elements?.count, 2)
        XCTAssertTrue(try registry.listing(caller: key()).contains { $0.wireName == "app_about" })
        XCTAssertTrue(try registry.listing(caller: key()).contains { $0.wireName == "sessions_wait" }, "a daily tool with Full control")
        XCTAssertFalse(try registry.listing(caller: key(full: false)).contains { $0.wireName == "sessions_wait" })
        let small = try BackendDeckCoreCatalogueRegistry(metadata: [spec("sessions.list")] + describe)
        XCTAssertEqual(Set(try small.listing(caller: key(compact: true)).map(\.wireName)), ["sessions_list", "tools_describe", "tools_run", "tools_look"])
        let missingDescribe = try BackendDeckCoreCatalogueRegistry(metadata: [spec("sessions.list"), spec("app.about")])
        XCTAssertEqual(try missingDescribe.listing(caller: key(compact: true)).map(\.wireName), ["sessions_list"])
        let denied = try registry.listing(granted: ["sessions.list"], caller: key(compact: true))
        XCTAssertEqual(denied.map(\.wireName), ["sessions_list"])
    }
}
