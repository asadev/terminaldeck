import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

@Suite("Portable saved work on a scratch second Mac", .serialized)
struct AppCloud2PortableHomesTests {
    struct Disk: Sendable {
        let root: URL
        init() throws {
            root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("scratch-portable-homes-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        func url(_ path: String) -> URL { root.appendingPathComponent(path) }
        func write(_ path: String, _ bytes: Data) throws {
            let target = url(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target)
        }
        func places(_ side: String) -> [BackendCloudBootFilesPlace] {
            [.init(kind: .claude, identity: "system", root: url(side + "/home/.claude")),
             .init(kind: .codex, identity: "system", root: url(side + "/home/.codex"))]
        }
        func paths(_ side: String) throws -> BackendArrivalPaths {
            var anchors = try [BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .home), localPath: url(side + "/home").path)]
            for place in places(side) {
                anchors.append(try .init(identity: PortablePath(anchor: .project, projectId: "ai-" + place.kind.rawValue,
                    rootId: BackendCloudInstructionSecrets.token(place.identity)), localPath: place.root.path))
            }
            return try .init(anchors: anchors)
        }
        func rawStore(_ side: String) -> BackendCloudLooseKeyFiles {
            BackendCloudLooseKeyFiles(stateRoot: url(side + "/state"), paths: { try paths(side) }, roots: { [] },
                sourceId: "instruction-secrets", inventoryRow: "I09", domain: .app,
                explicitFiles: { try BackendCloudInstructionSecrets.files(places: places(side),
                    hootRoot: url(side + "/hoot"), home: url(side + "/home")) }, requireWriter: {})
        }
        func store(_ side: String) -> BackendProjectSecretFilesSavedDeleteOwner {
            rawStore(side).deleteRuleStore(stateRoot: url(side + "/delete-owner"), gate: { true }, serviceClock: { CloudSyncBytes.now() })
        }
        func keys(_ seed: UInt8) -> CloudSecretsStoreKeys {
            .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 41, count: 32)),
                local: SymmetricKey(data: Data(repeating: seed, count: 32)))
        }
    }

    @Test func savedWorkAndGlobalPreferencesArriveWithSourceOfflineAndBecomeIdle() async throws {
        let clock = ContinuousClock(), started = clock.now, disk = try Disk()
        defer { try? FileManager.default.removeItem(at: disk.root) }
        var expected: [String: Data] = [:]
        let directories = [".claude/plans", ".claude/tasks", ".claude/file-history", ".claude/scheduled-tasks",
                           ".claude/agent-memory-local", ".claude/uploads", ".codex/automations", ".codex/plans", ".codex/tasks",
                           ".codex/file-history", ".codex/dictation-history", ".codex/visualizations", ".codex/pets"]
        for directory in directories {
            for index in 0..<24 { expected[directory + "/saved-\(index).txt"] = Data("saved work \(index)".utf8) }
        }
        expected[".claude/file-history/original@v1"] = Data((0..<131_103).map { UInt8($0 % 251) })
        expected[".codex/transcription-history.jsonl"] = Data("{\"text\":\"Saved dictation\"}\n".utf8)
        expected[".gitconfig"] = Data("[user]\n name = Fixture\n".utf8)
        expected[".config/gh/config.yml"] = Data("git_protocol: ssh\n".utf8)
        for (path, bytes) in expected { try disk.write("A/home/" + path, bytes) }
        for place in disk.places("B") { try FileManager.default.createDirectory(at: place.root, withIntermediateDirectories: true) }
        // Source caches and live process files never enter either transport.
        try disk.write("A/home/.codex/plugins/cache/package/tool.txt", Data("cache".utf8))
        try disk.write("A/home/.claude/tasks/worker.lock", Data("runtime".utf8))
        let source = disk.store("A"); await source.use(keys: disk.keys(51))
        let capturedAt = clock.now, records = try await source.capture(), captured = clock.now
        #expect(records.count > expected.count)
        #expect(try BackendCloudInstructionSecrets.files(places: disk.places("A"), hootRoot: disk.url("A/hoot"), home: disk.url("A/home")).count == expected.count)
        let ordinary = try BackendCloudBootFiles(deviceId: UUID().uuidString.lowercased(), stateRoot: disk.url("A/ordinary"))
        try await ordinary.setPlaces(disk.places("A"))
        let inventory = try await ordinary.sourceInventory()
        #expect(inventory.allSatisfy { $0.items == 0 })
        try FileManager.default.removeItem(at: disk.url("A/home"))
        let receiver = disk.store("B"); await receiver.use(keys: disk.keys(52))
        for record in records.reversed() {
            try await receiver.validate(record)
            let outcome = try await receiver.merge(record)
            #expect(try await receiver.verify(record, outcome: outcome))
        }
        for (path, bytes) in expected { #expect(try Data(contentsOf: disk.url("B/home/" + path)) == bytes) }
        #expect(!FileManager.default.fileExists(atPath: disk.url("B/home/.claude/tasks/worker.lock").path))
        #expect(!FileManager.default.fileExists(atPath: disk.url("B/home/.codex/plugins/cache/package/tool.txt").path))
        let placed = clock.now, baseline = try await receiver.capture()
        let idleAt = clock.now, idle = try await receiver.capture()
        #expect(idle == baseline)
        print("Portable homes live-shape: files=\(expected.count), parts=\(records.count), capture=\(capturedAt.duration(to: captured)), placement=\(captured.duration(to: placed)), idle=\(idleAt.duration(to: clock.now)), changed=0, total=\(started.duration(to: clock.now))")
    }

    @Test func newerLocalWorkSurvivesArrival() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        try disk.write("A/home/.claude/plans/work.md", Data("source version".utf8))
        try disk.write("B/home/.claude/plans/work.md", Data("newer receiving work".utf8))
        let source = disk.store("A"), receiver = disk.store("B")
        await source.use(keys: disk.keys(51)); await receiver.use(keys: disk.keys(52))
        for record in try await source.capture().reversed() { _ = try await receiver.merge(record) }
        #expect(try Data(contentsOf: disk.url("B/home/.claude/plans/work.md")) == Data("newer receiving work".utf8))
    }

    @Test func handDeletedPrivateSkillAndWorkStayAbsentAfterNewerArrivalAndRestart() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        let paths = [".claude/skills/private/.env", ".codex/plans/private.md"]
        for path in paths { try disk.write("A/home/" + path, Data("original private fixture".utf8)) }
        for place in disk.places("B") { try FileManager.default.createDirectory(at: place.root, withIntermediateDirectories: true) }
        let source = disk.store("A"), receiver = disk.rawStore("B")
        await source.use(keys: disk.keys(51)); await receiver.use(keys: disk.keys(52))
        let original = try await source.capture()
        for record in original.reversed() {
            let result = try await receiver.merge(record)
            #expect(try await receiver.verify(record, outcome: result))
        }
        for path in paths {
            #expect(try Data(contentsOf: disk.url("B/home/" + path)) == Data("original private fixture".utf8))
            try FileManager.default.removeItem(at: disk.url("B/home/" + path))
            try disk.write("A/home/" + path, Data(repeating: 65, count: 40_000))
        }
        // Reproduce the raw source's old saved request, before it had a delete owner.
        // Those legacy requests must not authorize placement after the upgrade.
        let keys = disk.keys(52)
        let account = keys.shared(Data("loose-file-account".utf8))
        for record in original where record.payload.raw["parent"].string == nil {
            let marker = try #require(AES.GCM.seal(Data([1]), using: keys.local).combined)
            try disk.write("B/state/loose-key-parts/" + account + "/" + record.recordId + "-requested", marker)
        }
        // Reopen before any delete scan, with both manifest-first and part-first replay.
        let reopened = disk.store("B"); await reopened.use(keys: disk.keys(52))
        let newer = try await source.capture()
        for record in newer { _ = try await reopened.merge(record) }
        for path in paths { #expect(!FileManager.default.fileExists(atPath: disk.url("B/home/" + path).path)) }
        _ = try await reopened.capture()
        #expect(try await reopened.notHere().count == 2)
        let restarted = disk.store("B"); await restarted.use(keys: disk.keys(52))
        for record in newer.reversed() { _ = try await restarted.merge(record) }
        for path in paths { #expect(!FileManager.default.fileExists(atPath: disk.url("B/home/" + path).path)) }
        let missing = try await restarted.notHere()
        #expect(missing.count == 2)
        #expect(try await restarted.bringBack(missing.map(\.item), to: .thisMac).count == 2)
        for path in paths { #expect(try Data(contentsOf: disk.url("B/home/" + path)) == Data(repeating: 65, count: 40_000)) }
    }

    @Test func launchPresetUsesSettingsOwnerAndMapsHomePaths() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        try disk.write("A/home/.claude/launch.json", try JSONSerialization.data(withJSONObject: ["cwd": disk.url("A/home/Projects/Work").path, "name": "Work"]))
        for place in disk.places("B") { try FileManager.default.createDirectory(at: place.root, withIntermediateDirectories: true) }
        func settings(_ side: String) -> BackendCloudAISettingsStore {
            let context = BackendCloudAISettingsStore.Context(places: disk.places(side), home: disk.url(side + "/home"),
                dataRoot: disk.url(side + "/data"), appID: "fixture", device: UUID().uuidString.lowercased(), commands: [:], tool: { "/usr/bin/" + $0.toolId })
            return BackendCloudAISettingsStore(stateRoot: disk.url(side + "/settings-state"), context: { context })
        }
        let source = settings("A"), receiver = settings("B")
        await source.use(keys: disk.keys(51)); await receiver.use(keys: disk.keys(52))
        let records = try await source.capture()
        #expect(records.contains { $0.recordId.hasSuffix("launch.json") })
        try FileManager.default.removeItem(at: disk.url("A/home"))
        for record in records { let status = try await receiver.merge(record); #expect(try await receiver.verify(record, outcome: status)) }
        let received = try NativeRPCValue.parseJSON(Data(contentsOf: disk.url("B/home/.claude/launch.json")))
        #expect(received["cwd"].string == disk.url("B/home/Projects/Work").path)
        #expect(received["name"].string == "Work")
    }
}
