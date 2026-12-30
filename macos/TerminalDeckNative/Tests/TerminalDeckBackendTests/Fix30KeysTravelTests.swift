import Foundation
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// 30 Dec, row 4a: a key made for an AI app on one Mac works on his other Mac by itself; a revoked one works nowhere.
struct Fix30KeysTravelTests {
    private func scratch() throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".fix30-keys-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func input(_ name: String, level: String = "full") -> NativeRPCValue {
        .object([.init("name", .string(name)), .init("level", .string(level)), .init("askFirst", .bool(false)), .init("folders", .null)])
    }
    private func send(_ from: BackendDeckCoreSecurityAccessKeys, _ to: BackendDeckCoreSecurityAccessKeys) async throws -> CloudApplyStatus {
        let bytes = try await from.cloudSettingsBytes(home: "/Users/from")
        let outcome = try await to.cloudSettingsApply(bytes, home: "/Users/to")
        if outcome != .keptBoth { #expect(try await to.cloudSettingsVerify(bytes, home: "/Users/to")) }
        return outcome
    }
    private func names(_ keys: BackendDeckCoreSecurityAccessKeys) async -> [String] { await keys.list().compactMap { $0["name"].string }.sorted() }

    @Test func aKeyMadeOnOneMacWorksOnTheOtherWithItsSwitches() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let b = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        let made = try await a.create(input("Duet"), agentDoor: true)
        let bytes = try await a.cloudSettingsBytes(home: "/Users/a")
        #expect(!String(decoding: bytes, as: UTF8.self).contains(try #require(made["key"].string)), "only its digest travels")
        #expect(try await send(a, b) == .applied)
        let there = try #require(await b.match(made["key"].string))
        #expect(there["name"].string == "Duet")
        #expect(there["waitingForKeyHere"].bool != true)
        #expect(there["alsoHashes"].isNullish && there["cloudArrived"].isNullish && there["hash"].isNullish, "nothing of it is shown")
        #expect(b.permitsLeadDelivery(id: try #require(there["id"].string)), "with the same powers")
        // It is still there after a restart, and the two lists are one: nothing goes round between the Macs.
        let again = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        #expect(await again.match(made["key"].string)?["name"].string == "Duet")
        let file = try Data(contentsOf: await a.file)
        #expect(try await send(b, a) == .alreadyPresent)
        #expect(try await Data(contentsOf: a.file) == file, "nothing differs, nothing is written")
        #expect(try await send(a, again) == .alreadyPresent, "also after a restart")
        #expect(try await a.cloudSettingsBytes(home: "/Users/x") == b.cloudSettingsBytes(home: "/Users/x"))
    }

    @Test func oneNameMadeOnBothMacsAcceptsBothKeysAndARevokeEndsBothEverywhere() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let b = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        let onA = try await a.create(input("Claude")), onB = try await b.create(input("Claude"))
        #expect(try await send(a, b) == .applied)
        #expect(try await send(b, a) == .applied)
        for keys in [a, b] {
            #expect(await names(keys) == ["Claude"])
            #expect(await keys.match(onA["key"].string) != nil)
            #expect(await keys.match(onB["key"].string) != nil)
        }
        try await Task.sleep(nanoseconds: 5_000_000)
        #expect(try await b.revoke(id: try #require(onB["view"]["id"].string)))
        #expect(try await send(b, a) == .applied)
        #expect(await names(a).isEmpty)
        #expect(await a.match(onA["key"].string) == nil)
        #expect(await a.match(onB["key"].string) == nil)
        // Its old list never brings either key back.
        _ = try await send(a, b)
        #expect(await names(b).isEmpty)
    }

    /// Revoked and made again under the same name before the other Mac hears of either: only the new key works there.
    @Test func aRevokedKeyMadeAgainLeavesTheOldOneDeadOnTheOtherMac() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let b = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        let old = try await a.create(input("Duet"))
        #expect(try await send(a, b) == .applied)
        // The other Mac changed a switch of it and has not sent that yet.
        try await Task.sleep(nanoseconds: 5_000_000)
        _ = try await b.setLevel(id: try #require(await b.match(old["key"].string)?["id"].string), level: .string("work"))
        let late = try await b.cloudSettingsBytes(home: "/Users/b")
        try await Task.sleep(nanoseconds: 5_000_000)
        #expect(try await a.revoke(id: try #require(old["view"]["id"].string)))
        let new = try await a.create(input("Duet"))
        _ = try await send(a, b)
        #expect(await b.match(old["key"].string) == nil)
        #expect(await b.match(new["key"].string)?["name"].string == "Duet")
        #expect(await names(b) == ["Duet"])
        // The late list, sent before the other Mac heard of the revoke, wakes nothing up.
        _ = try await a.cloudSettingsApply(late, home: "/Users/a")
        #expect(await a.match(old["key"].string) == nil)
        #expect(await a.match(new["key"].string) != nil)
    }

    @Test func aKeyRenamedOnOneMacStaysThatKeyOnTheOther() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let b = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        let made = try await a.create(input("Claude"))
        _ = try await send(a, b)
        try await Task.sleep(nanoseconds: 5_000_000)
        _ = try await a.rename(id: try #require(made["view"]["id"].string), name: .string("Phone"))
        #expect(try await send(a, b) == .applied)
        #expect(await names(b) == ["Phone"])
        #expect(await b.match(made["key"].string)?["name"].string == "Phone")
    }

    /// A Mac with an older version sends no credentials: its key is listed as before, and works once that Mac is updated.
    @Test func aKeyFromAnOlderVersionStartsToWorkWhenThatMacIsUpdated() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let b = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        let made = try await a.create(input("Duet"))
        let sent = try await a.cloudSettingsBytes(home: "/Users/a")
        let rows = try #require(try NativeRPCValue.parseJSON(sent).elements)
        let older = try NativeRPCValue.array(rows.filter { !$0["name"].isNullish }).encodedJSON()
        #expect(try await b.cloudSettingsApply(older, home: "/Users/b") == .applied)
        #expect(await b.match(made["key"].string) == nil)
        #expect(await b.list().first?["waitingForKeyHere"].bool == true)
        #expect(try await send(a, b) == .applied)
        #expect(await b.match(made["key"].string)?["waitingForKeyHere"].bool != true)
        #expect(await b.match(made["key"].string) != nil)
        #expect(await names(b) == ["Duet"])
    }
}
