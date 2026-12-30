import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 26 Dec: what a key's AI is shown says truly what a call can do, so it has no reason to ask when it only looks.
final class HonestMarksTests: XCTestCase {
    typealias V = NativeRPCValue
    typealias Describe = BackendDeckCoreCatalogueDescribe
    private func key(full: Bool = true, compact: Bool = false) -> BackendDeckCoreSecurityCaller {
        .init(kind: .key, tiers: full ? [.read, .act, .alter] : [.read, .act], keyID: "lark", askFirst: !full, compactList: compact, agentDoor: full)
    }
    private func spec(_ id: String, _ tier: BackendMCPTier = .read, held: Bool = false) throws -> BackendDeckCoreCatalogueMetadata {
        .init(tool: try .init(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"), description: "Fixture " + id,
            inputSchema: .object([.init("type", .string("object")), .init("properties", .object([]))]), tier: tier), title: id, index: held ? "Held" : nil)
    }
    private func catalogue() throws -> [BackendDeckCoreCatalogueMetadata] {
        try [spec("sessions.list"), spec("sessions.send", .act), spec("sessions.chat"), spec("devices.tree", held: true), spec("devices.tap", .act, held: true),
             spec("devices.open", .act, held: true), spec("browser.read", held: true), spec("browser.close", .act, held: true), spec("app.about", held: true)] + Describe.tools(catalogue: { [] }).metadata
    }
    private func listed(_ caller: BackendDeckCoreSecurityCaller) throws -> [String: V] {
        Dictionary(uniqueKeysWithValues: try Describe.wireListing(metadata: catalogue(), caller: caller, granted: nil).map { ($0["name"].string ?? "", $0) })
    }

    func testAKeyWithFullControlSeesTheDailyToolsWithTheirOwnMarks() throws {
        let rows = try listed(key())
        for name in ["devices_tree", "devices_tap", "browser_read", "tools_look", "tools_run"] { XCTAssertNotNil(rows[name], name) }
        XCTAssertNil(rows["app_about"], "the rest stays behind tools_run")
        func mark(_ name: String, _ mark: String) -> Bool? { rows[name]?["annotations"][mark].bool }
        XCTAssertEqual(mark("devices_tree", "readOnlyHint"), true); XCTAssertEqual(mark("tools_look", "readOnlyHint"), true)
        XCTAssertEqual(mark("devices_tap", "readOnlyHint"), false); XCTAssertEqual(mark("devices_tap", "destructiveHint"), false)
        XCTAssertEqual(mark("tools_run", "readOnlyHint"), false); XCTAssertEqual(mark("tools_run", "destructiveHint"), true)
        XCTAssertEqual(mark("sessions_chat", "readOnlyHint"), false, "it can also say and stop")
        XCTAssertEqual(mark("browser_read", "openWorldHint"), true); XCTAssertEqual(mark("devices_tree", "openWorldHint"), false)
        XCTAssertEqual(mark("browser_close", "idempotentHint"), true); XCTAssertNil(mark("devices_open", "idempotentHint"), "create makes another one every time"); XCTAssertNil(mark("devices_tap", "idempotentHint"))
    }
    func testAnOrdinaryKeyAndHootKeepTheirLists() throws {
        for caller in [key(full: false), .local] {
            let rows = try listed(caller)
            for name in ["devices_tree", "devices_tap", "tools_look"] { XCTAssertNil(rows[name], name) }
        }
        XCTAssertFalse(try listed(.local).values.contains { $0["inputSchema"]["properties"].has("askedByOwner") || $0["inputSchema"]["properties"].has("for") })
        XCTAssertNotNil(try listed(key(compact: true))["devices_tap"], "a new key has the daily tools too")
    }
    /// Codex on this Mac asks its person before a changing tool that reaches the open web.
    func testTheSessionsOfThisMacKeepTheirBrowserMark() throws {
        let session = BackendDeckCoreSecurityCaller(kind: .session, tiers: [.read, .act, .alter], sessionID: "s1", machineID: "")
        let browser = try spec("browser.read")
        for caller in [BackendDeckCoreSecurityCaller.local, session] {
            XCTAssertEqual(browser.advertisedValue(to: caller)["annotations"]["openWorldHint"], .bool(false))
            let listed = try Describe.wireListing(metadata: [browser], caller: caller, granted: nil)
            XCTAssertEqual(listed.first?["annotations"]["openWorldHint"], .bool(false))
        }
        XCTAssertEqual(browser.advertisedValue(to: key(full: false))["annotations"]["openWorldHint"], .bool(true))
    }
    func testOnlyAKeyIsShownTheTwoShortArguments() throws {
        let rows = try listed(key())
        XCTAssertTrue(rows["sessions_send"]?["inputSchema"]["properties"].has("askedByOwner") == true)
        XCTAssertTrue(rows["devices_open"]?["inputSchema"]["properties"].has("for") == true)
        XCTAssertFalse(rows["devices_tree"]?["inputSchema"]["properties"].has("for") == true)
    }

    func testToolsLookReadsAndRefusesEveryChange() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HonestMarksTests-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let ran = BackendDeckCoreSecurityTestBox<[String]>([]), gate = BackendDeckCoreSecurityTestBox<BackendDeckCoreSecurityControl?>(nil)
        func policy(_ id: String, _ tier: BackendMCPTier, raises: Bool = false) throws -> BackendDeckCoreSecurityToolPolicy {
            .init(tool: try spec(id, tier).tool, summary: { _, _ in id }, run: { args, context in
                if raises { _ = try await XCTUnwrap(gate.get()).prepareEffect(context: context, tool: id, arguments: args, tier: .act, sentence: "Change it", ownerMustAnswer: false) }
                ran.edit { $0.append(id) }; return .init(value: .bool(true))
            })
        }
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: directory), consent: .init(ask: { _ in false }),
            policies: [policy("devices.tree", .read), policy("devices.tap", .act), policy("chats.queue", .read, raises: true)] + Describe.tools(catalogue: { [] }).policies, checkArguments: { _, _ in })
        gate.set(control)
        func look(_ name: String) async -> BackendDeckCoreSecurityCallResult {
            await control.call(name: "tools_look", arguments: .object([.init("name", .string(name)), .init("arguments", .object([]))]), options: .init(caller: key()))
        }
        let tree = await look("devices_tree"); XCTAssertTrue(tree.ok, tree.error ?? "")
        for name in ["devices_tap", "chats_queue"] {
            let refused = await look(name); XCTAssertFalse(refused.ok, name)
            XCTAssertTrue(refused.error?.contains("use tools_run") == true, refused.error ?? "")
        }
        XCTAssertEqual(ran.get(), ["devices.tree"])
        let run = await look("tools_run"); XCTAssertFalse(run.ok)
        let wrong = await look("device_tre"); XCTAssertTrue(wrong.error?.contains("Did you mean devices_tree") == true, wrong.error ?? "")
        let session = await control.call(name: "tools_look", arguments: .object([.init("name", .string("devices_tree"))]), options: .init(caller: .init(kind: .session, tiers: [.read], sessionID: "s1", machineID: ""), granted: ["devices.tree"]))
        XCTAssertFalse(session.ok, "only keys have it")
    }
    func testTheThreeClosestNames() {
        let names = ["devices_tap", "devices_type", "devices_tree", "sessions_list", "files_read", "commands_run"]
        XCTAssertEqual(BackendDeckCoreToolNames.closest("simulator_tap", among: names).first, "devices_tap")
        XCTAssertEqual(BackendDeckCoreToolNames.closest("mcp__deck__files.reed", among: names).first, "files_read")
        XCTAssertEqual(BackendDeckCoreToolNames.closest("run_command", among: names).first, "commands_run")
        XCTAssertEqual(BackendDeckCoreToolNames.closest("devices_tpe", among: names).count, 3)
        XCTAssertEqual(BackendDeckCoreToolNames.hint("x", among: []), "")
    }
}
