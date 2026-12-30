import CryptoKit
import Darwin
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

private struct AppCloudFixtureCipher: BackendAccountVaultCipher {
    let key: SymmetricKey
    func available() -> Bool { true }
    func prepareForWrites(existingVault: Bool) throws {}
    func encrypt(_ text: String, existingVault: Bool) throws -> Data {
        try AES.GCM.seal(Data(text.utf8), using: key).combined!
    }
    func decrypt(_ blob: Data) throws -> String {
        String(decoding: try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: key), as: UTF8.self)
    }
}

@Suite("App Cloud files: live shape", .serialized)
struct AppCloudFilesLiveShapeTests {
    struct Fixture: Sendable {
        let root: URL
        init() throws {
            // In the home folder, as the app's real data is, and never beside the sources: a build under /private/tmp put it
            // there, where Foundation spells an existing file "/tmp/..." and a removed one "/private/tmp/...". The removed
            // picture then no longer counted as inside its own folder, and came back (26 Dec).
            root = CloudBrainMemoryFixture.approvedRoot.appendingPathComponent("scratch-app-cloud-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        func url(_ path: String) -> URL { root.appendingPathComponent(path) }
        func folder(_ path: String) throws { try FileManager.default.createDirectory(at: url(path), withIntermediateDirectories: true) }
        func write(_ path: String, _ bytes: Data) throws {
            try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url(path))
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
        func settings(_ name: String, key: UInt8) async throws -> BackendAGSStore {
            try folder(name + "/data/remote")
            let store = BackendAGSStore(persistence: try .init(directory: url(name + "/data/remote"), ownership: .exclusive),
                cipher: AppCloudFixtureCipher(key: SymmetricKey(data: Data(repeating: key, count: 32))))
            try await store.start(); return store
        }
        func paths(_ name: String) throws -> BackendArrivalPaths {
            var anchors = try [BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .home), localPath: url(name).path),
                BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .deck), localPath: url(name + "/data").path)]
            let kinds: [CloudBootFilesPlaceKind] = [.claude, .codex, .gemini, .agents, .claude, .codex]
            for (home, kind) in kinds.enumerated() {
                anchors.append(try .init(identity: PortablePath(anchor: .project, projectId: "ai-" + kind.rawValue,
                    rootId: BackendCloudInstructionSecrets.token("profile-\(home)")), localPath: url(name + "/home-\(home)").path))
            }
            return try .init(anchors: anchors)
        }
        func sealed(_ name: String, places: [BackendCloudBootFilesPlace]) -> BackendCloudLooseKeyFiles {
            BackendCloudLooseKeyFiles(stateRoot: url(name + "/sealed-instructions"), paths: { try paths(name) }, roots: { [] },
                sourceId: "instruction-secrets", inventoryRow: "I09", domain: .app,
                deckFiles: ["hoot/CLAUDE.md"], explicitFiles: { try BackendCloudInstructionSecrets.files(places: places, hootRoot: url(name + "/data/hoot")) },
                requireWriter: {})
        }
        func keys(_ local: UInt8) -> CloudSecretsStoreKeys {
            .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 4, count: 32)), local: SymmetricKey(data: Data(repeating: local, count: 32)))
        }
    }
    static func operations(_ adapter: BackendCloudBootFiles) async throws -> [CloudOperation] {
        var result: [CloudOperation] = []
        for try await page in await adapter.snapshotPages(cut: .init(snapshotId: UUID().uuidString, at: CloudSyncBytes.now(), watermarks: [:])) {
            result += page.operations
        }
        return result
    }
    static func apply(_ adapter: BackendCloudBootFiles, _ operations: [CloudOperation], device: String) async throws {
        for start in stride(from: 0, to: operations.count, by: 200) {
            let page = Array(operations[start..<min(start + 200, operations.count)])
            let prepared = try await adapter.validateIncoming(page, files: [])
            let receipt = try await adapter.applyPrepared(prepared, origin: .init(deviceId: device, sequence: .init(UInt64(start + 1))))
            #expect(try await adapter.verify(receipt).verified)
        }
    }
    static func move(_ records: [CloudSecretRecord], to store: any CloudSecretsLogicalStore) async throws {
        for record in records.reversed() {
            try await store.validate(record)
            let outcome = try await store.merge(record)
            #expect(try await store.verify(record, outcome: outcome))
        }
    }

    @Test func thousandsOfOriginalAssetsSettingsAnd276ScreenshotsArriveOnAnEmptySecondMac() async throws {
        let f = try Fixture(); defer { f.remove() }
        let clock = ContinuousClock(), start = clock.now
        let deviceA = UUID().uuidString.lowercased(), deviceB = UUID().uuidString.lowercased()
        let kinds: [CloudBootFilesPlaceKind] = [.claude, .codex, .gemini, .agents, .claude, .codex]
        var aPlaces: [BackendCloudBootFilesPlace] = [], bPlaces: [BackendCloudBootFilesPlace] = []
        var expected: [String: String] = [:]
        var totalBytes = 0
        let large = Data((0..<(10 * 1024 * 1024 + 79)).map { UInt8($0 % 251) })
        for (home, kind) in kinds.enumerated() {
            try f.folder("A/home-\(home)"); try f.folder("B/home-\(home)")
            aPlaces.append(.init(kind: kind, identity: "profile-\(home)", root: f.url("A/home-\(home)")))
            bPlaces.append(.init(kind: kind, identity: "profile-\(home)", root: f.url("B/home-\(home)")))
            for n in 0..<512 {
                let suffix = ["png", "ttf", "sh", "zip"][n % 4]
                let relative = "skills/fixture/assets/file-\(n)." + suffix
                let bytes: Data
                if n == 0 { bytes = large }
                else if suffix == "sh" { bytes = Data("#!/bin/sh\nexit 0\n".utf8) }
                else { bytes = Data([0, 0x89, UInt8(n % 251), UInt8(home)] + [UInt8](repeating: UInt8(n % 251), count: 128)) }
                try f.write("A/home-\(home)/" + relative, bytes)
                expected["home-\(home)/" + relative] = CloudSyncBytes.hash(bytes); totalBytes += bytes.count
            }
            // Binary files outside skills also belong to the instruction-file owner.
            if kind != .agents {
                let relative = "agents/fixture/assets/picture.png"
                try f.write("A/home-\(home)/" + relative, Data([0, 0x89, 1, 2]))
                expected["home-\(home)/" + relative] = CloudSyncBytes.hash(Data([0, 0x89, 1, 2])); totalBytes += 4
            }
        }
        // Existing exclusions survive, and a secret-bearing guard file uses sealed parts. fix9 C46: the released scope; an
        // ordinary skill asset is never secret-scanned (ordinary text matched the patterns and ~956 files stopped travelling).
        try f.write("A/home-0/skills/.trash/old.png", large)
        try f.write("A/home-1/plugins/cache/cached.png", Data([0, 1]))
        let privateBytes = Data("Authorization: Bearer fixture-only-value-12345678901234567890\n".utf8)
        try f.write("A/home-0/hooks/private.sh", privateBytes)
        try f.write("A/home-0/skills/fixture/.env", Data("FIXTURE=private-value\n".utf8))
        try f.write("A/data/hoot/CLAUDE.md", Data("Use these personal Hoot instructions.\n".utf8))
        let preparedAt = clock.now
        let a = try BackendCloudBootFiles(deviceId: deviceA, stateRoot: f.url("A/boot"))
        let b = try BackendCloudBootFiles(deviceId: deviceB, stateRoot: f.url("B/boot"))
        await a.setAutoAccept(true); await b.setAutoAccept(true)
        try await a.setPlaces(aPlaces); try await b.setPlaces(bPlaces)
        let files = try await Self.operations(a)
        #expect(files.allSatisfy { !$0.source.recordId.contains(".trash") && !$0.source.recordId.contains("plugins/cache") && !$0.source.recordId.hasSuffix("private.sh") })
        let capturedAt = clock.now
        try await Self.apply(b, files, device: deviceA)
        for (relative, hash) in expected { #expect(CloudSyncBytes.hash(try Data(contentsOf: f.url("B/" + relative))) == hash) }
        let placedAt = clock.now
        let sealedA = f.sealed("A", places: aPlaces), sealedB = f.sealed("B", places: bPlaces)
        await sealedA.use(keys: f.keys(8)); await sealedB.use(keys: f.keys(9))
        let sealedFiles = try await sealedA.capture()
        try await Self.move(sealedFiles, to: sealedB)
        #expect(try Data(contentsOf: f.url("B/home-0/hooks/private.sh")) == privateBytes)
        #expect(try Data(contentsOf: f.url("B/home-0/skills/fixture/.env")) == Data("FIXTURE=private-value\n".utf8))
        #expect(try Data(contentsOf: f.url("B/data/hoot/CLAUDE.md")) == Data(contentsOf: f.url("A/data/hoot/CLAUDE.md")))
        let settingsA = try await f.settings("A", key: 11), settingsB = try await f.settings("B", key: 12)
        let defaults = AGSDefaults(providers: ["codex": .init(provider: "codex", model: "fixture-model", effort: "high", environment: ["FIXTURE_VALUE": "fixture-only-environment"] )])
        try await settingsA.saveDefaults(defaults, expectedRevision: 0)
        let agsA = BackendCloudAGSSettingsStore(stateRoot: f.url("A/sealed-ags"), owner: { settingsA })
        let agsB = BackendCloudAGSSettingsStore(stateRoot: f.url("B/sealed-ags"), owner: { settingsB })
        await agsA.use(keys: f.keys(8)); await agsB.use(keys: f.keys(9))
        #expect(try await agsB.capture().isEmpty, "A new Mac's untouched defaults must not replace the account")
        let options = try await agsA.capture()
        try await Self.move(options, to: agsB)
        #expect(try await settingsB.defaults() == defaults)
        #expect(try Data(contentsOf: f.url("A/data/remote/ags-settings.json")) != Data(contentsOf: f.url("B/data/remote/ags-settings.json")))
        let hootA = try BackendCloudBrainAppChats.adapter(dataRoot: f.url("A/data"), hootRoot: f.url("A/data/hoot"), deviceId: deviceA, stateRoot: f.url("A/chats"))
        let hootB = try BackendCloudBrainAppChats.adapter(dataRoot: f.url("B/data"), hootRoot: f.url("B/data/hoot"), deviceId: deviceB, stateRoot: f.url("B/chats"))
        for n in 0..<276 { try f.write("A/data/hoot/screenshots/\(n).png", Data([0, 0x89, UInt8(n % 251)] + [UInt8](repeating: 7, count: 1024))) }
        let chats = try await CloudBrainFilesFixture.snapshot(hootA)
        _ = try await CloudBrainFilesFixture.apply(hootB, chats.operations, device: deviceA)
        for n in 0..<276 {
            #expect(try Data(contentsOf: f.url("B/data/hoot/screenshots/\(n).png")) == Data(contentsOf: f.url("A/data/hoot/screenshots/\(n).png")))
        }
        let allPlacedAt = clock.now
        try FileManager.default.removeItem(at: f.url("A/data/hoot/screenshots/0.png"))
        _ = try await hootA.reconcile()
        try f.write("B/data/hoot/screenshots/0.png", Data([0, 0x89, 42]))
        _ = try await hootB.reconcile()
        let editedPictures = try await CloudBrainFilesFixture.local(hootB)
        let reopenedHootA = try BackendCloudBrainAppChats.adapter(dataRoot: f.url("A/data"), hootRoot: f.url("A/data/hoot"), deviceId: deviceA, stateRoot: f.url("A/chats"))
        _ = try await CloudBrainFilesFixture.apply(reopenedHootA, editedPictures.operations, device: deviceB)
        #expect(!FileManager.default.fileExists(atPath: f.url("A/data/hoot/screenshots/0.png").path))
        #expect(try Data(contentsOf: f.url("B/data/hoot/screenshots/0.png")) == Data([0, 0x89, 42]))
        let deleted = "home-0/skills/fixture/assets/file-1.ttf"
        try FileManager.default.removeItem(at: f.url("A/" + deleted))
        try await a.refresh()
        try await Task.sleep(for: .milliseconds(3100))
        try await a.lookAgainAtMissing()
        #expect(!FileManager.default.fileExists(atPath: f.url("A/" + deleted).path))
        #expect(FileManager.default.fileExists(atPath: f.url("B/" + deleted).path))
        let afterDelete = try await Self.operations(a)
        #expect(afterDelete.allSatisfy { $0.kind == .put })
        // A restart and replay do not undo the lasting device-only removal.
        let reopenedA = try BackendCloudBootFiles(deviceId: deviceA, stateRoot: f.url("A/boot"))
        await reopenedA.setAutoAccept(true); try await reopenedA.setPlaces(aPlaces)
        try await Self.apply(reopenedA, try await Self.operations(b), device: deviceB)
        #expect(!FileManager.default.fileExists(atPath: f.url("A/" + deleted).path))
        #expect(try await reopenedA.notHere().count == 1)
        var cursor: String?
        while let change = try await b.localChange(after: cursor) { cursor = change.cursor }
        let quietStart = clock.now
        try await b.refresh()
        #expect(try await b.localChange(after: cursor) == nil)
        let quiet = quietStart.duration(to: clock.now)
        let timing = "assets=\(expected.count), homes=6, largeFiles=6, assetBytes=\(totalBytes), screenshots=276, screenshotBytes=283452, bootOperations=\(files.count), sealedRecords=\(sealedFiles.count), settingsRecords=\(options.count), fixture=\(start.duration(to: preparedAt)), capture=\(preparedAt.duration(to: capturedAt)), bootPlacement=\(capturedAt.duration(to: placedAt)), otherPlacement=\(placedAt.duration(to: allPlacedAt)), idle=\(quiet), total=\(start.duration(to: clock.now))"
        print("APP_CLOUD_LIVE_SHAPE " + timing)
        let evidence = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("night/codex/app-cloud-live-shape.txt")
        try Data(timing.utf8).write(to: evidence)
    }

    @Test func theBootPumpWaitsForAnOlderMacWithoutSendingNewBinaryRecords() async throws {
        let f = try Fixture(); defer { f.remove() }
        try f.write("A/home/agents/fixture/image.png", Data([0, 0x89, 1]))
        let a = try BackendCloudBootFiles(deviceId: UUID().uuidString, stateRoot: f.url("A/boot"))
        await a.setFileKindsGate { false }
        try await a.setPlaces([.init(kind: .claude, identity: "fixture", root: f.url("A/home"))])
        #expect(try await a.sourceInventory().allSatisfy { !$0.complete })
        #expect(try await a.localChange(after: nil) == nil)
        await #expect(throws: CloudFailure.gateClosed) { try await Self.operations(a) }
        let outbox = CloudBootFilesOutboxFixture()
        try await a.start(outbox: outbox, subjectHash: String(repeating: "a", count: 64))
        try await Task.sleep(for: .milliseconds(250))
        #expect(await outbox.count() == 0)
        await a.setFileKindsGate { true }
        try await a.refresh()
        for _ in 0..<100 {
            if await outbox.count() == 1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await outbox.count() == 1)
        await a.stop()
    }

    @Test func privateFilesStillTravelWhenTheProviderCacheCannotBeRead() throws {
        let f = try Fixture(); defer { f.remove() }
        try f.write("A/codex/skills/fixture/.env", Data("FIXTURE=private-value\n".utf8))
        try f.write("A/codex/plugins/cache/runtime/item.json", Data("{}".utf8))
        try f.write("A/codex/skills/.trash/old/.env", Data("FIXTURE=old\n".utf8))
        try f.write("A/data/hoot/CLAUDE.md", Data("Personal instructions.\n".utf8))
        let cache = f.url("A/codex/plugins/cache"), trash = f.url("A/codex/skills/.trash")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: cache.path)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: trash.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cache.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: trash.path)
        }
        let files = try BackendCloudInstructionSecrets.files(places: [.init(kind: .codex, identity: "fixture", root: f.url("A/codex"))], hootRoot: f.url("A/data/hoot"))
        #expect(Set(files) == [f.url("A/codex/skills/fixture/.env").path, f.url("A/data/hoot/CLAUDE.md").path])
    }

    @Test func unseenOlderMultipartSettingsCannotUndoANewerSavedReset() async throws {
        let f = try Fixture(); defer { f.remove() }
        let source = try await f.settings("A", key: 11), destination = try await f.settings("B", key: 12)
        var profiles: [String: AGSAgentSettings] = [:]
        for n in 0..<40 { profiles["agent-\(n)"] = .init(provider: "codex", model: "older-choice", environment: ["FIXTURE": String(repeating: "x", count: 1000)]) }
        let oldBytes = try CloudSecretsCanonical.encode(BackendAGSStore.CloudSettings(defaults: .init(), profiles: profiles))
        #expect(try await source.cloudSettingsApply(oldBytes, expecting: nil) == .applied)
        let a = BackendCloudAGSSettingsStore(stateRoot: f.url("A/sealed"), owner: { source })
        let b = BackendCloudAGSSettingsStore(stateRoot: f.url("B/sealed"), owner: { destination })
        await a.use(keys: f.keys(1)); await b.use(keys: f.keys(2))
        let older = try await a.capture()
        #expect(older.count > 1)
        for record in older.dropLast() { _ = try await b.merge(record) }
        try await destination.saveDefaults(.init(providers: ["codex": .init(provider: "codex", model: "newer-choice")]), expectedRevision: 0)
        _ = try await b.capture()
        try await destination.saveDefaults(.init(), expectedRevision: 1)
        _ = try await b.capture()
        let reset = try await destination.cloudSettingsBytes()
        #expect(try await !destination.cloudSettingsNeverSaved())
        #expect(try await b.merge(try #require(older.last)) == .keptBoth)
        #expect(try await destination.cloudSettingsBytes() == reset)
        // The settings owner independently refuses stale callers with no matching base,
        // even though the person's saved reset has the same values as initial defaults.
        #expect(try await destination.cloudSettingsApply(oldBytes, expecting: nil) == .keptBoth)
        #expect(try await destination.cloudSettingsBytes() == reset)
    }

    /// C15: each Mac's own edit moves the shared base, so later edits from either Mac keep applying.
    @Test func agentSettingsKeepTravellingAfterEachMacEdits() async throws {
        let f = try Fixture(); defer { f.remove() }
        let mini = try await f.settings("A", key: 11), book = try await f.settings("B", key: 12)
        func choice(_ model: String) -> AGSDefaults { .init(providers: ["codex": .init(provider: "codex", model: model)]) }
        try await mini.saveDefaults(choice("s0"), expectedRevision: 0)
        let a = BackendCloudAGSSettingsStore(stateRoot: f.url("A/sealed"), owner: { mini })
        let b = BackendCloudAGSSettingsStore(stateRoot: f.url("B/sealed"), owner: { book })
        await a.use(keys: f.keys(1)); await b.use(keys: f.keys(2))
        try await Self.move(a.capture(), to: b)
        try await mini.saveDefaults(choice("s1"), expectedRevision: mini.currentRevision())
        try await Self.move(a.capture(), to: b)
        #expect(try await book.defaults() == choice("s1"))
        try await book.saveDefaults(choice("s2"), expectedRevision: book.currentRevision())
        try await Self.move(b.capture(), to: a)
        #expect(try await mini.defaults() == choice("s2"), "The other Mac's later edit applies after this Mac published its own")
        try await mini.saveDefaults(choice("s3"), expectedRevision: mini.currentRevision())
        try await Self.move(a.capture(), to: b)
        #expect(try await book.defaults() == choice("s3"))
    }

    /// C16: home paths travel home-relative and a profile only this Mac has is never removed.
    @Test func arrivingAgentSettingsMapHomeAndKeepLocalOnlyProfiles() async throws {
        let f = try Fixture(); defer { f.remove() }
        let here = try await f.settings("B", key: 12)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        try await here.saveProfile("agent-local", settings: .init(provider: "codex", model: "mine", workingFolder: home + "/Projects/Mine"), expectedRevision: 0)
        let sent = try await here.cloudSettingsBytes()
        #expect(String(decoding: sent, as: UTF8.self).contains("${TD_HOME}/Projects/Mine"))
        #expect(!String(decoding: sent, as: UTF8.self).contains(home + "/Projects/Mine"))
        let other = BackendAGSStore.CloudSettings(defaults: .init(), profiles: ["agent-other": .init(provider: "codex", model: "theirs",
            hooks: [.init(command: "${TD_HOME}/bin/check")], environment: ["TOOLS": "${TD_HOME}/tools"], workingFolder: "${TD_HOME}/Projects/Theirs")])
        let arrived = try CloudSecretsCanonical.encode(other)
        #expect(try await here.cloudSettingsApply(arrived, expecting: CloudSyncBytes.hash(sent)) == .applied)
        #expect(try await here.profile("agent-local")?.workingFolder == home + "/Projects/Mine")
        let placed = try #require(try await here.profile("agent-other"))
        #expect(placed.workingFolder == home + "/Projects/Theirs")
        #expect(placed.environment["TOOLS"] == home + "/tools" && placed.hooks.first?.command == home + "/bin/check")
        #expect(try await here.cloudSettingsContain(arrived))
    }

    @Test func gatesHoldNewRecordsAndMultipartSettingsSurviveRestart() async throws {
        let f = try Fixture(); defer { f.remove() }
        let source = try await f.settings("A", key: 11), destination = try await f.settings("B", key: 12)
        // More than one sealed piece, using actual owner validation and vault persistence.
        var profiles: [String: AGSAgentSettings] = [:]
        for n in 0..<80 { profiles["agent-\(n)"] = .init(provider: "codex", model: "fixture-model", environment: ["FIXTURE": String(repeating: "x", count: 1000)]) }
        let document = BackendAGSStore.CloudSettings(defaults: .init(), profiles: profiles)
        _ = try await source.cloudSettingsApply(CloudSecretsCanonical.encode(document), expecting: nil)
        let a = BackendCloudAGSSettingsStore(stateRoot: f.url("A/sealed"), owner: { source })
        let b = BackendCloudAGSSettingsStore(stateRoot: f.url("B/sealed"), owner: { destination })
        let blocked = BackendCloudAGSSettingsStore(stateRoot: f.url("A/blocked"), owner: { source }, gate: { false })
        await a.use(keys: f.keys(1)); await b.use(keys: f.keys(2)); await blocked.use(keys: f.keys(1))
        await #expect(throws: BackendCloudFilesWaiting.self) { try await blocked.capture() }
        let records = try await a.capture()
        #expect(records.count > 1)
        for record in records.dropLast() { _ = try await b.merge(record) }
        #expect(try await destination.profile("agent-0") == nil)
        let resumed = BackendCloudAGSSettingsStore(stateRoot: f.url("B/sealed"), owner: { destination })
        await resumed.use(keys: f.keys(2))
        try await Self.move([try #require(records.last)], to: resumed)
        let sourceBytes = try await source.cloudSettingsBytes()
        let destinationBytes = try await destination.cloudSettingsBytes()
        #expect(sourceBytes == destinationBytes)
        let newerDefaults = AGSDefaults(providers: ["codex": .init(provider: "codex", model: "later-choice")])
        try await source.saveDefaults(newerDefaults, expectedRevision: 1)
        try await Self.move(a.capture(), to: resumed)
        #expect(try await destination.defaults() == newerDefaults)
        try await Self.move(records, to: resumed)
        #expect(try await destination.defaults() == newerDefaults, "Replaying a completed older document must not roll settings back")
        try await source.saveDefaults(.init(), expectedRevision: 2)
        try await Self.move(a.capture(), to: resumed)
        #expect(try await destination.cloudSettingsBytes() == sourceBytes, "An intentional return to earlier values is a new revision")
        let offFiles = BackendCloudLooseKeyFiles(stateRoot: f.url("files-off"), paths: { try f.paths("A") }, roots: { [] },
            sourceId: "instruction-secrets", inventoryRow: "I09", domain: .app, captureGate: { false }, requireWriter: {})
        await offFiles.use(keys: f.keys(1))
        await #expect(throws: BackendCloudFilesWaiting.self) { try await offFiles.capture() }
    }
}
