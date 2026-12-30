import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 26 Dec: one switch, "Everything Hoot can do", and the places that forgot a key which stands in for Hoot.
/// Each place runs twice: such a key passes, an ordinary Full control key is still refused.
final class StandsInForHootTests: XCTestCase, @unchecked Sendable {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("stands-in-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func appCaller(full: Bool) -> BackendDeckToolsAppCaller {
        .init(kind: .key, keyName: "Lark", keyID: "lark", fullControlKey: full)
    }
    private func access(_ who: BackendDeckToolsAppCaller) -> BackendDeckToolsAppAccess {
        .init(caller: { _ in who }, knownFolder: { _, folder in folder }, session: { _, _ in .null }, runnableProject: { _, folder in folder },
              rpc: { _ in .init(caller: .nativeApp, ownerID: "test") }, authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
    }
    private func context(_ tools: [String]) -> BackendMCPCallContext {
        .init(sessionID: "", machineID: "", projectRoot: nil, attended: true, allowedTools: Set(tools),
              allowedTiers: [.read, .act, .alter], cancellation: .init())
    }

    // MARK: The switch

    func testOneCallGivesALimitedKeyEverythingAndOffTakesOnlyTheMarkAway() async throws {
        let keys = BackendDeckCoreSecurityAccessKeys(directory: try directory())
        let made = try await keys.create(.object([.init("name", .string("Lark")), .init("level", .string("work")),
            .init("folders", .array([.string("/fixture/one")]))]))
        let id = try XCTUnwrap(made["view"]["id"].string)
        let before = await keys.caller(id: id, nameAtArrival: "Lark")
        XCTAssertFalse(before.standsInForHoot)
        let on = try await keys.setEverythingHootCan(id: id, on: .bool(true))
        XCTAssertEqual(on, ["level", "askFirst", "tasks", "folders", "agentDoor"])
        let full = await keys.caller(id: id, nameAtArrival: "Lark")
        XCTAssertTrue(full.standsInForHoot && full.tasks && full.folders == nil)
        let again = try await keys.setEverythingHootCan(id: id, on: .bool(true))
        XCTAssertEqual(again, [])
        let kept = await keys.match(made["key"].string)
        XCTAssertEqual(kept?["id"].string, id, "the app keeps its key")
        let off = try await keys.setEverythingHootCan(id: id, on: .bool(false))
        XCTAssertEqual(off, ["agentDoor"])
        let after = await keys.caller(id: id, nameAtArrival: "Lark")
        XCTAssertTrue(after.isFullControlKey && after.tasks && after.folders == nil)
        XCTAssertFalse(after.standsInForHoot)
    }
    func testAnIntegrationKeyAndAMissingKeyAreRefused() async throws {
        let keys = BackendDeckCoreSecurityAccessKeys(directory: try directory())
        let made = try await keys.create(.object([.init("name", .string("Orders")), .init("level", .string("look")), .init("crmOnly", .bool(true))]))
        for id in [try XCTUnwrap(made["view"]["id"].string), "absent"] {
            do { _ = try await keys.setEverythingHootCan(id: id, on: .bool(true)); XCTFail("Must be refused") }
            catch let error as NativeRPCError { XCTAssertEqual(error.code, "key-refused") }
        }
    }
    func testTheSettingsSwitchIsTheOwnersAndTheListSaysWhichKeyHasIt() async throws {
        let keys = BackendDeckCoreSecurityAccessKeys(directory: try directory()), registry = NativeChannelRegistry()
        let channels = BackendDeckCoreEventsAIApps(keys: keys, port: { nil }, folders: { [] })
        let subscription = try await channels.register(in: registry, ownerID: "fixture", isApprover: { $0.ownerID == "owner" })
        defer { subscription.cancel() }
        let made = try await keys.create(.object([.init("name", .string("Lark")), .init("level", .string("full"))]))
        let id = try XCTUnwrap(made["view"]["id"].string)
        let owner = NativeRPCContext(caller: .nativeApp, ownerID: "owner"), other = NativeRPCContext(caller: .nativeApp, ownerID: "other")
        do { _ = try await registry.invoke("ai-apps:everything", context: other, arguments: [.string(id), .bool(true)]); XCTFail("Only the app's own window") }
        catch {}
        let still = await keys.caller(id: id, nameAtArrival: "Lark")
        XCTAssertFalse(still.standsInForHoot)
        for on in [true, false] {
            let answer = try await registry.invoke("ai-apps:everything", context: owner, arguments: [.string(id), .bool(on)])
            XCTAssertEqual(answer["ok"].bool, true)
            XCTAssertEqual(answer["state"]["keys"].elements?.first?["agentDoor"].bool == true, on)
        }
    }
    func testHootsToolTurnsItOnAndOffInOneCallAndAKeyCannot() async throws {
        let keys = BackendDeckCoreSecurityAccessKeys(directory: try directory()), registry = NativeChannelRegistry()
        let channels = BackendDeckCoreEventsAIApps(keys: keys, port: { nil }, folders: { [] })
        let subscription = try await channels.register(in: registry, ownerID: "fixture", isApprover: { $0.ownerID == "owner" })
        defer { subscription.cancel() }
        let made = try await keys.create(.object([.init("name", .string("Lark")), .init("level", .string("full"))]))
        let id = try XCTUnwrap(made["view"]["id"].string), owner = NativeRPCContext(caller: .nativeApp, ownerID: "owner")
        func change(_ on: Bool, by caller: BackendDeckCoreSecurityCaller) async throws -> NativeRPCValue {
            let request = NativeRPCValue.object([.init("id", .string(id)), .init("agentDoor", .bool(on))])
            return try await BackendConnectedAgentKeyPolicy.confirmAgentDoor(caller: caller, request: request, cancellation: .init()) {
                try await registry.invoke("ai-apps:confirm-agent-door", context: owner, arguments: [request])
            }
        }
        let hoot = BackendDeckCoreSecurityCaller(kind: .local, tiers: [.read, .act, .alter], sessionID: "hoot")
        let on = try await change(true, by: hoot)
        XCTAssertEqual(on["changed"].elements?.compactMap(\.string), ["askFirst", "tasks", "agentDoor"])
        let lark = await keys.caller(id: id, nameAtArrival: "Lark")
        XCTAssertTrue(lark.standsInForHoot)
        do { _ = try await change(false, by: lark); XCTFail("No key changes keys, not even its own") }
        catch let error as NativeRPCError { XCTAssertEqual(error.code, "not-permitted") }
        let off = try await change(false, by: hoot)
        XCTAssertEqual(off["agentDoor"].bool, false)
        let after = await keys.caller(id: id, nameAtArrival: "Lark")
        XCTAssertFalse(after.standsInForHoot)
    }

    // MARK: The places that forgot such a key

    func testAgentSettingsAndHooks() async throws {
        for full in [true, false] {
            let persistence = try BackendTaskPersistence(directory: URL(fileURLWithPath: "/tmp/stands-in-ags"), ownership: .memory)
            let store = BackendAGSStore(persistence: persistence, cipher: StandsInCipher()); try await store.start()
            let ran = StandsInCount(), saved = StandsInCount()
            let runner = BackendAGSHookRunner(execute: { _, _ in await ran.add() })
            let tools = try BackendAGSMCP.definitions(store: store, hooks: runner, access: access(appCaller(full: full)),
                scope: .init(require: { _, _, _ in }, baseProfile: { _ in .init() }, saveProfile: { _, _, _, _ in await saved.add() }))
            let context = context(BackendAGSMCP.toolIDs), hook = AGSAppHook(command: "true")
            let read = try await tools[0].handler(context, .object([]))
            XCTAssertEqual(read.isError, !full)
            // A hook in an agent's own settings makes it stronger, so an ordinary key may not save it.
            let wider = AGSAgentSettings(hooks: [.init(command: "true")])
            let profile = try await tools[1].handler(context, .object([.init("revision", .number(0)), .init("profile", .string("worker")),
                .init("settings", try BackendAGSCodec.value(wider))]))
            XCTAssertEqual(profile.isError, !full)
            let change = try await tools[1].handler(context, .object([.init("revision", .number(0)), .init("hook", try BackendAGSCodec.value(hook))]))
            XCTAssertEqual(change.isError, !full)
            let test = try await tools[2].handler(context, .object([.init("revision", .number(1)), .init("hook", .string(hook.id))]))
            XCTAssertEqual(test.isError, !full)
            let runs = await ran.value, saves = await saved.value
            XCTAssertEqual(runs, full ? 1 : 0); XCTAssertEqual(saves, full ? 1 : 0)
        }
    }
    func testOlderMemoryReading() async throws {
        for full in [true, false] {
            do {
                let scope = try await BackendDeckToolsAppMemory.scope(service: StandsInMemory(), access: access(appCaller(full: full)),
                    context: context(["memory.read"]), project: "/fixture/one")
                XCTAssertTrue(full, "An ordinary key must be refused")
                XCTAssertEqual(scope.spaces.compactMap { $0["id"].string }, ["hoot", "one"])
                XCTAssertTrue(scope.about.hasPrefix("Hoot's memory, and /fixture/one"), scope.about)
            } catch let error as NativeRPCError {
                XCTAssertFalse(full); XCTAssertEqual(error.code, "not-permitted")
            }
        }
    }
    func testTheNameInTheBin() throws {
        for full in [true, false] {
            let key = BackendDeckCoreSecurityCaller(kind: .key, tiers: [.read, .act, .alter], keyID: "lark", keyName: "Lark",
                askFirst: false, tasks: true, agentDoor: full)
            func actor() throws -> CloudDeleteActor {
                try BackendArrivalB10CallerScope.actor(caller: key, session: nil, deviceID: "00000000-0000-4000-8000-000000000010",
                    deviceName: "Fixture Mac", at: 42, group: UUID().uuidString.lowercased())
            }
            guard full else { XCTAssertThrowsError(try actor()); continue }
            let signed = try actor()
            XCTAssertEqual(signed.by, .ai); XCTAssertEqual(signed.agent, "Lark"); XCTAssertEqual(signed.macName, "Fixture Mac")
            // The Bin entry of an AI must carry a session name; the key's own name fills it.
            XCTAssertNoThrow(try BackendArrivalRecords.catalogDeleteIntent(signed.intent(place: "", scope: .everywhere),
                removals: [.init(kind: "memory", projectId: nil, items: try .init(1))]))
        }
    }
}

private struct StandsInCipher: BackendAccountVaultCipher {
    func available() -> Bool { true }
    func prepareForWrites(existingVault: Bool) throws {}
    func encrypt(_ text: String, existingVault: Bool) throws -> Data { Data(text.utf8) }
    func decrypt(_ blob: Data) throws -> String { String(decoding: blob, as: UTF8.self) }
}
private actor StandsInCount {
    var value = 0
    func add() { value += 1 }
}
private struct StandsInMemory: BackendDeckToolsAppMemoryService {
    private func space(_ id: String) -> NativeRPCValue { .object([.init("id", .string(id)), .init("label", .string(id))]) }
    func storeOf(_ session: NativeRPCValue) async throws -> String? { nil }
    func codexSpaceFor(_ store: String) async throws -> NativeRPCValue? { nil }
    func claudeSpaceFor(_ store: String, cwd: String) async throws -> NativeRPCValue? { nil }
    func hootSpace() async throws -> NativeRPCValue? { space("hoot") }
    func spacesForProject(_ folder: String) async throws -> [NativeRPCValue] { [space("one")] }
    func searchIn(_ query: String, spaces: [String], limit: Int) async throws -> [NativeRPCValue] { [] }
    func notes(_ space: String) async throws -> [NativeRPCValue] { [] }
    func graph(_ space: String) async throws -> NativeRPCValue { .object([]) }
    func read(_ space: String, path: String) async throws -> NativeRPCValue { .object([]) }
}
