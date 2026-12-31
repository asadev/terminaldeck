import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// fix9 stage B, lane "secrets": private instruction files and AI-app keys between his Macs.
@Suite("fix9 secrets: private files and AI-app keys between Macs", .serialized)
struct Fix9SecretsLaneTests {
    typealias Disk = AppCloud2PortableHomesTests.Disk

    private func ready(_ disk: Disk, _ sides: [String]) throws {
        for side in sides { for place in disk.places(side) { try FileManager.default.createDirectory(at: place.root, withIntermediateDirectories: true) } }
    }
    private func text(_ disk: Disk, _ path: String) throws -> String { String(decoding: try Data(contentsOf: disk.url(path)), as: UTF8.self) }

    // C25: the Mac that receives second keeps its own file and never claims to replace the first Mac's; the home folder
    // named inside ~/.gitconfig arrives as the receiving Mac's own.
    @Test func c25_secondMacKeepsItsOwnGitconfigAndHomePathsAreMapped() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        try ready(disk, ["A", "B", "C"])
        let homeA = disk.url("A/home").path, homeC = disk.url("C/home").path
        let mineA = "[credential]\n\thelper = \(homeA)/bin/helper\n"
        try disk.write("A/home/.gitconfig", Data(mineA.utf8))
        try disk.write("B/home/.gitconfig", Data("[user]\n\tname = B\n".utf8))
        let a = disk.rawStore("A"), b = disk.rawStore("B"), c = disk.rawStore("C")
        await a.use(keys: disk.keys(61)); await b.use(keys: disk.keys(62)); await c.use(keys: disk.keys(63))
        let fromA = try await a.capture()
        let manifest = try #require(fromA.first { $0.payload.raw["parent"].string == nil })
        var outcome = CloudApplyStatus.alreadyPresent
        for record in fromA.reversed() { outcome = try await b.merge(record) }
        #expect(outcome == .keptBoth)
        #expect(try text(disk, "B/home/.gitconfig") == "[user]\n\tname = B\n")
        // The adapter's conflict read-back, then B's ordinary capture: B's file goes out as its own first copy.
        _ = try await b.capture(recordIds: [manifest.recordId])
        let fromB = try await b.capture()
        let bManifest = try #require(fromB.first { $0.payload.raw["parent"].string == nil })
        #expect(bManifest.payload.raw["base"].isNullish, "B's file never claims to replace A's")
        for record in fromB.reversed() { _ = try await a.merge(record) }
        #expect(try text(disk, "A/home/.gitconfig") == mineA, "A keeps its own .gitconfig")
        // A new Mac gets A's settings with its own home folder.
        for record in fromA.reversed() { _ = try await c.merge(record) }
        #expect(try text(disk, "C/home/.gitconfig") == "[credential]\n\thelper = \(homeC)/bin/helper\n")
        #expect(try await c.capture() == (try await c.capture()), "idle after placing")
    }

    // C26: going back to an earlier version is kept and travels; the app never writes the newer one back.
    @Test func c26_revertedFileStaysRevertedAndTravels() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        try ready(disk, ["A", "B"])
        let path = "home/.claude/plans/work.md"
        try disk.write("A/" + path, Data("W".utf8))
        let a = disk.rawStore("A"), b = disk.rawStore("B")
        await a.use(keys: disk.keys(61)); await b.use(keys: disk.keys(62))
        for record in try await a.capture().reversed() { _ = try await b.merge(record) }
        #expect(try text(disk, "B/" + path) == "W")
        try disk.write("A/" + path, Data("X".utf8))
        for record in try await a.capture().reversed() { _ = try await b.merge(record) }
        #expect(try text(disk, "B/" + path) == "X")
        try disk.write("A/" + path, Data("W".utf8))
        let reverted = try await a.capture()
        #expect(try text(disk, "A/" + path) == "W", "his revert is not undone")
        for record in reverted.reversed() { _ = try await b.merge(record) }
        #expect(try text(disk, "B/" + path) == "W", "his revert reaches the other Mac")
    }

    // C28: a private instruction file an AI deleted goes everywhere (into the Bin), through the same witness as key files.
    @Test func c28_aiDeleteOfPrivateFileGoesEverywhere() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        try ready(disk, ["A"])
        try disk.write("A/home/.claude/skills/x/.env", Data("TOKEN=made-up".utf8))
        let vanished = BackendCloudKeysVanished(who: { _, _, _ in .ai(session: "Night work", agent: nil, command: Date(), group: UUID().uuidString) },
            device: { "a" }, deviceName: { "Mac A" }, judgesAbsence: false)
        let owner = disk.rawStore("A").deleteRuleStore(stateRoot: disk.url("A/delete-owner"), gate: { true },
            serviceClock: { CloudSyncBytes.now() }, vanished: vanished)
        await owner.use(keys: disk.keys(61))
        let records = try await owner.capture()
        #expect(!records.isEmpty)
        try FileManager.default.removeItem(at: disk.url("A/home/.claude/skills/x/.env"))
        _ = try await owner.capture()
        #expect(try await owner.captureRemovals().count == records.count, "the file and its parts leave every device")
        #expect(try await owner.binGroups().first?.session == "Night work")
    }

    final class Count: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func add() { lock.withLock { n += 1 } }
        var value: Int { lock.withLock { n } }
    }

    // C29: an idle capture does not place this Mac's own files again (no folder lookups, no part decrypts per file).
    @Test func c29_idleCaptureDoesNotReplaceOwnFiles() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        try ready(disk, ["A"])
        for index in 0..<20 { try disk.write("A/home/.claude/plans/p\(index).md", Data("plan \(index)".utf8)) }
        let prepared = Count()
        let store = BackendCloudLooseKeyFiles(stateRoot: disk.url("A/state"), paths: { try disk.paths("A") }, roots: { [] },
            sourceId: "instruction-secrets", inventoryRow: "I09", domain: .app, preparePath: { _ in prepared.add() },
            explicitFiles: { try BackendCloudInstructionSecrets.files(places: disk.places("A"), hootRoot: disk.url("A/hoot"), home: disk.url("A/home")) },
            requireWriter: {})
        await store.use(keys: disk.keys(61))
        let first = try await store.capture()
        let before = prepared.value
        let idle = try await store.capture()
        #expect(idle == first)
        #expect(prepared.value == before, "own files are not placed again at every look")
    }

    // C30: one file that cannot be read is left out by itself; the others still travel.
    @Test func c30_unreadableFileIsLeftOutAlone() async throws {
        let disk = try Disk()
        let locked = disk.url("A/home/.claude/plans/locked.md")
        defer { chmod(locked.path, 0o644); try? FileManager.default.removeItem(at: disk.root) }
        try ready(disk, ["A"])
        try disk.write("A/home/.claude/plans/open.md", Data("open".utf8))
        try disk.write("A/home/.claude/plans/locked.md", Data("locked".utf8))
        #expect(chmod(locked.path, 0) == 0)
        let found = try await BackendCloudInstructionSecrets.Inventory().files(places: disk.places("A"), hootRoot: disk.url("A/hoot"), home: disk.url("A/home"))
        #expect(found.contains(disk.url("A/home/.claude/plans/open.md").path))
        #expect(!found.contains(locked.path))
    }

    // Idle load (31 Dec): a kept answer is asked before the path rules; what is new, changed or gone is still seen.
    @Test func aSecondLookAnswersTheSameAndSeesWhatChanged() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        try ready(disk, ["A"])
        let home = "A/home/.claude/"
        for name in ["plans/open.md", "plans/gone.md", "skills/x/SKILL.md", "skills/x/.env", "plans/mine.local.md"] { try disk.write(home + name, Data("text".utf8)) }
        let inventory = BackendCloudInstructionSecrets.Inventory()
        func look() async throws -> Set<String> {
            Set(try await inventory.files(places: disk.places("A"), hootRoot: disk.url("A/hoot"), home: disk.url("A/home")))
        }
        func path(_ name: String) -> String { disk.url(home + name).path }
        let first = try await look()
        #expect(first.isSuperset(of: ["plans/open.md", "plans/gone.md", "skills/x/.env"].map(path)))
        #expect(first.isDisjoint(with: ["skills/x/SKILL.md", "plans/mine.local.md"].map(path)))
        #expect(try await look() == first)
        try disk.write(home + "plans/new.md", Data("text".utf8)); try disk.write(home + "plans/open.md", Data("other text".utf8))
        try FileManager.default.removeItem(atPath: path("plans/gone.md"))
        #expect(try await look() == first.subtracting([path("plans/gone.md")]).union([path("plans/new.md")]))
    }

    // C38: a key file inside a project folder is owned by key-files only.
    @Test func c38_projectKeyFileIsNotOwnedTwice() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        try ready(disk, ["A"])
        try disk.write("A/proj/.claude/skills/x/.env", Data("TOKEN=made-up".utf8))
        try disk.write("A/home/.claude/skills/x/.env", Data("TOKEN=made-up".utf8))
        let places = disk.places("A") + [BackendCloudBootFilesPlace(kind: .project, identity: "primary", root: disk.url("A/proj"),
            chosen: true, projectID: "p1", rootID: "primary")]
        let found = try BackendCloudInstructionSecrets.files(places: places, hootRoot: disk.url("A/hoot"), home: disk.url("A/home"))
        #expect(!found.contains(disk.url("A/proj/.claude/skills/x/.env").path))
        #expect(found.contains(disk.url("A/home/.claude/skills/x/.env").path))
        #expect(BackendArrivalKeys.keyFilesClaim(relative: ".claude/skills/x/.env"))
        #expect(!BackendArrivalKeys.keyFilesClaim(relative: ".claude/plans/work.md"))
    }

    // SV4 (31 Dec): his own file with two names is not read again while it stays the same; a write through the other name is seen.
    @Test func aFileWithTwoNamesIsReadOnceAndAWriteThroughItsOtherNameIsSeen() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        try ready(disk, ["A"])
        let history = disk.url("A/home/.claude/file-history/one/v1"), hook = disk.url("A/home/.claude/hooks/check.sh"), other = disk.url("A/other-name")
        try disk.write("A/home/.claude/file-history/one/v1", Data("text".utf8))
        try disk.write("A/home/.claude/hooks/check.sh", Data("echo checked\n".utf8))
        try FileManager.default.linkItem(at: history, to: disk.url("A/history-other-name"))
        try FileManager.default.linkItem(at: hook, to: other)
        let inventory = BackendCloudInstructionSecrets.Inventory()
        func look() async throws -> [String] {
            try await inventory.files(places: disk.places("A"), hootRoot: disk.url("A/hoot"), home: disk.url("A/home"))
        }
        let first = try await look()
        #expect(first.contains(history.path) && !first.contains(hook.path))
        #expect(await inventory.kept == 2, "both answers are kept although each file has two names")
        #expect(try await look() == first)
        // The same file, written in place through its other name: it holds a made-up key now.
        let handle = try FileHandle(forWritingTo: other)
        try handle.seekToEnd(); try handle.write(contentsOf: Data(("export KEY=sk-" + "ant-api03-" + String(repeating: "aB3x", count: 12) + "\n").utf8)); try handle.close()
        #expect(try await look().contains(hook.path))
        try FileManager.default.removeItem(at: other)
        #expect(try await look().contains(hook.path))
        #expect(await inventory.kept == 2)
    }

    // C31: the same unsigned approval request is tried with a growing pause, and not after it ran out.
    @Test func c31_approvalRetryBacksOffAndEnds() {
        let pauses = (0..<9).map { BackendCloudSecretsGraph.signatureRetryPause(after: $0) }
        #expect(pauses.first == 5_000)
        #expect(zip(pauses, pauses.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(pauses.last == 300_000)
        #expect(BackendCloudSecretsGraph.keepsTryingSignature(expired: false, tries: 40))
        #expect(BackendCloudSecretsGraph.keepsTryingSignature(expired: true, tries: 0))
        #expect(!BackendCloudSecretsGraph.keepsTryingSignature(expired: true, tries: 1))
    }

    // MARK: AI-app keys

    private func scratch() throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".fix9-keys-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func input(_ name: String, level: String = "full", askFirst: Bool = false) -> NativeRPCValue {
        .object([.init("name", .string(name)), .init("level", .string(level)), .init("askFirst", .bool(askFirst)), .init("folders", .null)])
    }

    // C27: a key made on another Mac never rewrites a working key of the same name here; a later change of it does.
    @Test func c27_madeElsewhereNeverRewritesAWorkingKeyHere() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let b = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        let local = try await b.create(input("Claude", level: "look", askFirst: true))
        let id = try #require(local["view"]["id"].string)
        let made = try await a.create(input("Claude"))
        #expect(try await b.cloudSettingsApply(a.cloudSettingsBytes(home: "/Users/a"), home: "/Users/b") == .keptBoth)
        #expect(await b.get(id: id)?["level"].string == "look")
        #expect(await b.get(id: id)?["askFirst"].bool == true)
        _ = try await a.setLevel(id: try #require(made["view"]["id"].string), level: .string("work"))
        #expect(try await b.cloudSettingsApply(a.cloudSettingsBytes(home: "/Users/a"), home: "/Users/b") == .applied)
        #expect(await b.get(id: id)?["level"].string == "work")
        let stillWorks = await b.match(local["key"].string) != nil
        #expect(stillWorks)
    }

    // C32: renaming a key does not bring the old name back as a dead key.
    // fix11 D17: the other Mac renames its own key in place, so both Macs list the new name only (this replaces the
    // fix9 line that expected the other Mac to keep the old name beside it: one list on every device).
    @Test func c32_renameLeavesNoGhost() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let b = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        let made = try await a.create(input("Claude"))
        _ = try await b.cloudSettingsApply(a.cloudSettingsBytes(home: "/Users/a"), home: "/Users/b")
        _ = try await a.rename(id: try #require(made["view"]["id"].string), name: .string("Hoot"))
        _ = try await b.cloudSettingsApply(a.cloudSettingsBytes(home: "/Users/a"), home: "/Users/b")
        #expect(await b.list().compactMap { $0["name"].string } == ["Hoot"])
        _ = try await a.cloudSettingsApply(b.cloudSettingsBytes(home: "/Users/b"), home: "/Users/a")
        #expect(await a.list().compactMap { $0["name"].string } == ["Hoot"])
    }

    // fix9 join C67: a key revoked inside the app (an AI's tool or his button) goes on every Mac; one made again after it stays.
    @Test func c67_revokeTravelsEverywhere() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let b = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        let made = try await a.create(input("Duet"))
        _ = try await a.create(input("Claude"))
        _ = try await b.cloudSettingsApply(a.cloudSettingsBytes(home: "/Users/a"), home: "/Users/b")
        #expect(Set(await b.list().compactMap { $0["name"].string }) == ["Claude", "Duet"])
        try await Task.sleep(nanoseconds: 5_000_000)
        #expect(try await a.revoke(id: try #require(made["view"]["id"].string)))
        let after = try await a.cloudSettingsBytes(home: "/Users/a")
        #expect(try await b.cloudSettingsApply(after, home: "/Users/b") == .applied)
        #expect(await b.list().compactMap { $0["name"].string } == ["Claude"], "the revoked key is gone here too")
        #expect(try await b.cloudSettingsVerify(after, home: "/Users/b"))
        // B's own list never brings it back to A, and a key made again later is kept.
        _ = try await a.cloudSettingsApply(b.cloudSettingsBytes(home: "/Users/b"), home: "/Users/a")
        #expect(await a.list().compactMap { $0["name"].string } == ["Claude"])
        try await Task.sleep(nanoseconds: 5_000_000)
        _ = try await b.create(input("Duet"))
        _ = try await b.cloudSettingsApply(after, home: "/Users/b")
        #expect(Set(await b.list().compactMap { $0["name"].string }) == ["Claude", "Duet"], "made again after the revoke: kept")
    }

    // C33/C66: two keys with one name, a door key whose rules changed, or one bad row never stop the others travelling.
    @Test func c33_c66_oneOddKeyNeverStopsTheOthers() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let b = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        _ = try await a.create(input("Duet"))
        _ = try await a.create(input("Duet", level: "look"))
        let door = try await a.create(input("Door"), agentDoor: true)
        _ = try await a.setTasks(id: try #require(door["view"]["id"].string), on: .bool(false))
        _ = try await a.create(input("Other"))
        let bytes = try await a.cloudSettingsBytes(home: "/Users/a")
        let rows = try #require(try NativeRPCValue.parseJSON(bytes).elements)
        #expect(rows.compactMap { $0["name"].string }.sorted() == ["Door", "Duet", "Other"])
        #expect(rows.first { $0["name"].string == "Door" }?["agentDoor"].bool == false)
        #expect(try await b.cloudSettingsApply(bytes, home: "/Users/b") == .applied)
        #expect(await b.list().count == 3)
        // One row this Mac cannot use is set aside by itself.
        let bad = NativeRPCValue.array(rows + [.object([.init("name", .string("Broken")), .init("level", .string("root"))])])
        let c = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("c"))
        #expect(try await c.cloudSettingsApply(bad.encodedJSON(), home: "/Users/c") == .keptBoth)
        #expect(await c.list().count == 3)
        // Two local keys with that name: both stay, nothing throws.
        #expect(try await a.cloudSettingsApply(bytes, home: "/Users/a") != .blocked)
    }

    // C34/C35/C65: a key from an older version (its list has no credentials) says it needs a key here, and making one
    // takes the choices made for it now.
    @Test func c34_c35_travelledKeyIsMarkedAndLinkTakesChosenPowers() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let b = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        _ = try await a.create(input("Duet"), agentDoor: true)
        let sent = try await a.cloudSettingsBytes(home: "/Users/a")
        let rows = try #require(try NativeRPCValue.parseJSON(sent).elements)
        let older = try NativeRPCValue.array(rows.filter { !$0["name"].isNullish }).encodedJSON()
        _ = try await b.cloudSettingsApply(older, home: "/Users/b")
        let waiting = try #require(await b.list().first)
        #expect(waiting["waitingForKeyHere"].bool == true)
        let linked = try await b.create(input("Duet", level: "look", askFirst: true))
        #expect(await b.list().count == 1)
        #expect(linked["view"]["level"].string == "look")
        #expect(linked["view"]["askFirst"].bool == true)
        #expect(linked["view"]["waitingForKeyHere"].bool != true)
        let id = try #require(linked["view"]["id"].string)
        #expect(!b.permitsLeadDelivery(id: id), "no agent door on a look-only key")
        // The agent door's own connect keeps the door's powers.
        let c = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("c"))
        _ = try await c.cloudSettingsApply(a.cloudSettingsBytes(home: "/Users/a"), home: "/Users/c")
        let doorLinked = try await c.create(input("Duet"), agentDoor: true)
        #expect(c.permitsLeadDelivery(id: try #require(doorLinked["view"]["id"].string)))
    }
}
