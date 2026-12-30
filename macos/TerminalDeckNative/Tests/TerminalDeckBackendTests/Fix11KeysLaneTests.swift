import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// One kind's items on one Mac, for the portable-records test.
private actor Fix11Shelf {
    var items: [String: NativeRPCValue] = [:]
    func all() -> [String: NativeRPCValue] { items }
    func put(_ id: String, _ entry: NativeRPCValue?) { items[id] = entry }
}

/// fix11 lane "keys": agent settings of a Mac coming back, AI-app key revoke and rename, the portable kinds'
/// "Not on this Mac · Bring back", the signing row and the kept conflict copies.
@Suite("fix11 keys: settings, keys and kept copies between Macs", .serialized)
struct Fix11KeysLaneTests {
    typealias Fixture = AppCloudFilesLiveShapeTests.Fixture

    private func scratch() throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".fix11-keys-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func input(_ name: String) -> NativeRPCValue {
        .object([.init("name", .string(name)), .init("level", .string("full")), .init("askFirst", .bool(false)), .init("folders", .null)])
    }
    private func names(_ keys: BackendDeckCoreSecurityAccessKeys) async -> Set<String> {
        Set(await keys.list().compactMap { $0["name"].string })
    }

    // D10: a Mac whose agent settings were changed earlier never passes them off as the newest because it reads or
    // publishes them last; the newer edit wins on both Macs, whichever order the two Macs meet in.
    @Test func d10_aMacComingBackNeverPassesOldSettingsOffAsNewest() async throws {
        func choice(_ model: String) -> AGSDefaults { .init(providers: ["codex": .init(provider: "codex", model: model)]) }
        for mergeFirst in [false, true] {
            let f = try Fixture(); defer { f.remove() }
            let mini = try await f.settings("A", key: 11), book = try await f.settings("B", key: 12)
            try await book.saveDefaults(choice("s0"), expectedRevision: 0)
            try await Task.sleep(nanoseconds: 5_000_000)
            try await mini.saveDefaults(choice("s1"), expectedRevision: 0)
            let a = BackendCloudAGSSettingsStore(stateRoot: f.url("A/sealed"), owner: { mini })
            let b = BackendCloudAGSSettingsStore(stateRoot: f.url("B/sealed"), owner: { book })
            await a.use(keys: f.keys(1)); await b.use(keys: f.keys(2))
            let fromMini = try await a.capture()
            try await Task.sleep(nanoseconds: 5_000_000)
            if mergeFirst {
                // The returning Mac hears from the other one before it ever published.
                try await AppCloudFilesLiveShapeTests.move(fromMini, to: b)
                try await AppCloudFilesLiveShapeTests.move(b.capture(), to: a)
            } else {
                // The returning Mac publishes last, with its older settings.
                let fromBook = try await b.capture()
                try await AppCloudFilesLiveShapeTests.move(fromBook, to: a)
                try await AppCloudFilesLiveShapeTests.move(fromMini, to: b)
            }
            #expect(try await mini.defaults() == choice("s1"), "mergeFirst=\(mergeFirst)")
            #expect(try await book.defaults() == choice("s1"), "the newer edit wins on both Macs (mergeFirst=\(mergeFirst))")
        }
    }

    // D17: a key revoked on one Mac and made again on another reaches the Mac that revoked it, whether or not the
    // other Mac had heard of the revoke before making it; afterwards both Macs hold the same list.
    @Test func d17_keyMadeAgainReachesTheMacThatRevokedIt() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let b = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        let made = try await a.create(input("Duet"))
        _ = try await a.create(input("Claude"))
        _ = try await b.cloudSettingsApply(a.cloudSettingsBytes(home: "/Users/a"), home: "/Users/b")
        try await Task.sleep(nanoseconds: 5_000_000)
        #expect(try await a.revoke(id: try #require(made["view"]["id"].string)))
        _ = try await b.cloudSettingsApply(a.cloudSettingsBytes(home: "/Users/a"), home: "/Users/b")
        #expect(await names(b) == ["Claude"])
        try await Task.sleep(nanoseconds: 5_000_000)
        _ = try await b.create(input("Duet"))
        #expect(try await a.cloudSettingsApply(b.cloudSettingsBytes(home: "/Users/b"), home: "/Users/a") == .applied)
        #expect(await names(a) == ["Claude", "Duet"])
        let travelled = await a.list().first(where: { $0["name"].string == "Duet" })
        #expect(travelled?["waitingForKeyHere"].bool != true, "30 Dec: the key itself came with it")
        #expect(try await b.cloudSettingsApply(a.cloudSettingsBytes(home: "/Users/a"), home: "/Users/b") != .keptBoth)
        #expect(await names(b) == ["Claude", "Duet"])
        #expect(try await a.cloudSettingsBytes(home: "/Users/x") == b.cloudSettingsBytes(home: "/Users/x"), "one list on both Macs")

        // Made on the other Mac before the revoke ever reached it: its making time travels once it hears of it.
        let c = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("c"))
        let d = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("d"))
        let old = try await c.create(input("Duet"))
        try await Task.sleep(nanoseconds: 5_000_000)
        #expect(try await c.revoke(id: try #require(old["view"]["id"].string)))
        try await Task.sleep(nanoseconds: 5_000_000)
        _ = try await d.create(input("Duet"))
        #expect(try await c.cloudSettingsApply(d.cloudSettingsBytes(home: "/Users/d"), home: "/Users/c") == .keptBoth)
        #expect(try await d.cloudSettingsApply(c.cloudSettingsBytes(home: "/Users/c"), home: "/Users/d") == .applied)
        #expect(await names(d) == ["Duet"], "made after the revoke: kept")
        #expect(try await c.cloudSettingsApply(d.cloudSettingsBytes(home: "/Users/d"), home: "/Users/c") == .applied)
        #expect(await names(c) == ["Duet"])
    }

    // D17: a rename travels as a rename: the other Mac's own key takes the new name and keeps working.
    @Test func d17_renameKeepsTheOtherMacsWorkingKey() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let b = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        let theirs = try await a.create(input("Claude"))
        let mine = try await b.create(input("Claude"))
        _ = try await b.cloudSettingsApply(a.cloudSettingsBytes(home: "/Users/a"), home: "/Users/b")
        try await Task.sleep(nanoseconds: 5_000_000)
        _ = try await a.rename(id: try #require(theirs["view"]["id"].string), name: .string("Hoot"))
        #expect(try await b.cloudSettingsApply(a.cloudSettingsBytes(home: "/Users/a"), home: "/Users/b") == .applied)
        #expect(await names(b) == ["Hoot"])
        let stillWorks = await b.match(mine["key"].string)
        #expect(stillWorks?["name"].string == "Hoot", "this Mac's own credential is kept")
        _ = try await a.cloudSettingsApply(b.cloudSettingsBytes(home: "/Users/b"), home: "/Users/a")
        #expect(await names(a) == ["Hoot"])
        let shown = try #require(await b.list().first)
        #expect(shown["renamedFrom"].isNullish, "the old name never shows")
    }

    // D17 (review): a key with the old name made on the other Mac after the rename is another key: it keeps its name
    // and its credential there, reaches the renaming Mac, and both Macs end on the same list.
    @Test func d17_keyMadeAfterTheRenameKeepsItsName() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let b = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        let theirs = try await a.create(input("Claude"))
        try await Task.sleep(nanoseconds: 5_000_000)
        _ = try await a.rename(id: try #require(theirs["view"]["id"].string), name: .string("Hoot"))
        try await Task.sleep(nanoseconds: 5_000_000)
        let mine = try await b.create(input("Claude"))
        #expect(try await b.cloudSettingsApply(a.cloudSettingsBytes(home: "/Users/a"), home: "/Users/b") == .applied)
        #expect(await names(b) == ["Claude", "Hoot"], "made after the rename: not renamed")
        #expect(await b.match(mine["key"].string)?["name"].string == "Claude", "its own credential and name are kept")
        #expect(try await a.cloudSettingsApply(b.cloudSettingsBytes(home: "/Users/b"), home: "/Users/a") == .applied)
        #expect(await names(a) == ["Claude", "Hoot"], "the renaming Mac takes it")
        #expect(try await b.cloudSettingsApply(a.cloudSettingsBytes(home: "/Users/a"), home: "/Users/b") != .keptBoth)
        #expect(try await a.cloudSettingsBytes(home: "/Users/x") == b.cloudSettingsBytes(home: "/Users/x"), "one list on both Macs")
    }

    // C29: a custom AI program removed by hand on this Mac is listed as Not on this Mac with its name and date, and
    // Bring back places the Cloud's copy again.
    @Test func c29_aProgramRemovedByHandIsListedAndComesBack() async throws {
        let f = try Fixture(); defer { f.remove() }
        func records(_ shelf: Fix11Shelf) -> BackendCloudPortableRecords {
            BackendCloudPortableRecords(source: "custom-cli-agents", read: { await shelf.all() },
                write: { id, value, _, at in await shelf.put(id, BackendCloudPortableRecords.entry(value, at: at)) },
                remove: { id, _ in await shelf.put(id, nil) },
                name: { _, entry in entry["value"]["label"].string })
        }
        // Keys in the order the sealed carrier reads them back (sorted), so the comparison below is of the whole value.
        let program = NativeRPCValue.object([.init("command", .string("~/bin/check")), .init("id", .string("p1")), .init("label", .string("My checker"))])
        let otherShelf = Fix11Shelf(), hereShelf = Fix11Shelf()
        await otherShelf.put("p1", BackendCloudPortableRecords.entry(program, at: 1000))
        let other = records(otherShelf).sealedStore(stateRoot: f.url("other/sealed"))
        let here = records(hereShelf).sealedStore(stateRoot: f.url("here/sealed"))
        await other.use(keys: f.keys(1)); await here.use(keys: f.keys(2))
        try await AppCloudFilesLiveShapeTests.move(other.capture(), to: here)
        #expect(await hereShelf.all()["p1"] != nil)
        #expect(try await here.notHere().isEmpty)
        await hereShelf.put("p1", nil)
        _ = try await here.capture()
        let listed = try await here.notHere()
        #expect(listed.map(\.item.name) == ["My checker"])
        #expect(listed.first?.mark == .notOnThisMac)
        #expect((listed.first?.at ?? 0) > 0, "with the date this Mac saw it gone")
        #expect(await here.canDeleteEverywhere() == false, "no bin buttons for this kind")
        let back = try await here.bringBack(listed.map(\.item), to: .thisMac)
        #expect(back.count == 1)
        #expect(await hereShelf.all()["p1"]?["value"] == program)
        #expect(try await here.notHere().isEmpty)
    }

    // C30: the signing row names a plain limit; it promises no permission window the app never opens.
    @Test func c30_signingRowPromisesNoWindow() {
        let line = BackendCloudSigningStore.waitingForOK.lowercased()
        #expect(!line.contains("ask"))
        #expect(!line.contains("permission"))
        #expect(!line.contains("stays on this mac"), "no kind is said to stay on one computer")
        #expect(line.contains("not in your cloud"))
    }

    // D16 (23 Dec): an AI sign-in from another Mac is never set aside as a conflict copy, and the
    // copies already kept here stay as they are, however old: nothing of his is removed on its own.
    @Test func d16_signInCopiesAreNeverSetAsideAndKeptCopiesStay() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let conflicts = BackendCloudSecretsConflicts(dataRoot: root, requireWriter: {})
        let folder = root.appendingPathComponent("cloud-secret-conflicts")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func operation(_ source: String) -> CloudOperation {
            .init(v: 1, opId: UUID().uuidString.lowercased(), originDevice: "other-mac", domain: "secrets", entityId: "item",
                  revision: "1", parents: [], kind: .put, source: .init(sourceId: source, recordId: "item"),
                  createdAt: 1, payload: CloudValue(.object([])), payloadHash: String(repeating: "0", count: 64))
        }
        func copy(_ source: String, daysAgo: Double) throws -> URL {
            let file = folder.appendingPathComponent(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
                + String(repeating: "a", count: 32) + ".json")
            try JSONEncoder().encode(operation(source)).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -daysAgo * 86_400)], ofItemAtPath: file.path)
            return file
        }
        let keptSignIn = try copy("provider-logins", daysAgo: 1)
        let old = try copy("key-files", daysAgo: 31)
        let fresh = try copy("key-files", daysAgo: 2)
        // Never kept: the sign-in is returned before anything is written.
        try await conflicts.retain(operation("provider-logins"))
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
            == Set([keptSignIn, old, fresh].map(\.lastPathComponent)), "no new copy, and every kept copy stays")
    }
}
