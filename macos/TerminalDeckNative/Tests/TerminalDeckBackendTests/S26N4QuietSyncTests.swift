import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Lane n4 (25 Dec), finding c7edc9768a7f: the Mac works less while it syncs. Fixtures only: made-up values, in-memory
/// keys, scratch folders, fake services.
@Suite("n4: a look reads only what moved")
@MainActor
struct S26N4QuietSyncTests {
    // MARK: A look reads only what moved

    private struct Rig {
        let service: CloudSecretsService
        let adapter: CloudSecretsLogicalAdapter
        let outbox: S26N4Outbox
    }
    private func rig(_ store: any CloudSecretsLogicalStore) async throws -> Rig {
        let client = try await CloudSecretsFixtureClient(server: CloudSecretsFixtureServer())
        try await client.coordinator.setup()
        let outbox = S26N4Outbox()
        let adapter = CloudSecretsLogicalAdapter(store: store, content: client.content, policy: client.policy, deviceId: client.device.deviceId,
            keepConflicts: { try await outbox.enqueue($0, files: []) }, retainIncomingConflict: { _ in })
        let service = try CloudSecretsService(recovery: client.coordinator, policy: client.policy, content: client.content, outbox: outbox,
            adapters: [adapter], prepareSynchronization: {}, restoreLocalStores: {})
        return Rig(service: service, adapter: adapter, outbox: outbox)
    }

    @Test func aSourceIsReadAgainOnlyWhenItSaysSomethingMoved() async throws {
        let store = S26N4Store("api", .apiKey), r = try await rig(store)
        #expect(try await r.service.captureIfMoved(sourceId: "api"))                 // the first look of a start reads whole
        #expect(try await r.service.captureIfMoved(sourceId: "api") == false)
        #expect(await store.captures == 1)
        await store.set("one", "fixture-changed")
        #expect(try await r.service.captureIfMoved(sourceId: "api"))
        #expect(await store.captures == 2)
        #expect(await r.outbox.queued == ["one", "one"])                             // the change went out
        // Somebody's own order ("Sync now", an owner's own change signal) always reads.
        _ = try await r.service.captureChanged(sourceId: "api")
        #expect(await store.captures == 3)
    }

    @Test func aChangeMadeDuringACaptureIsReadAtTheNextLook() async throws {
        let store = S26N4Store("api", .apiKey), r = try await rig(store)
        await store.changeDuringNextCapture("one", "fixture-late")
        #expect(try await r.service.captureIfMoved(sourceId: "api"))
        #expect(await r.outbox.queued.count == 1)
        #expect(try await r.service.captureIfMoved(sourceId: "api"))
        #expect(await r.outbox.queued.count == 2)                                    // the late value, not lost
    }

    @Test func aSourceThatCannotSayAFailedLookAndANewQueueAlwaysReadWhole() async throws {
        let silent = S26N4Store("api", .apiKey, says: false), a = try await rig(silent)
        _ = try await a.service.captureIfMoved(sourceId: "api"); _ = try await a.service.captureIfMoved(sourceId: "api")
        #expect(await silent.captures == 2)

        let failing = S26N4Store("api", .apiKey), b = try await rig(failing)
        await failing.fail(true)
        await #expect(throws: (any Error).self) { try await b.service.captureIfMoved(sourceId: "api") }
        await failing.fail(false)
        #expect(try await b.service.captureIfMoved(sourceId: "api"))
        #expect(await b.outbox.queued == ["one"])

        // The queue was rebuilt: what it held is gone, so everything goes out again.
        await b.outbox.rebuild()
        #expect(try await b.service.captureIfMoved(sourceId: "api"))
        #expect(await b.outbox.queued == ["one"])
    }

    @Test func onceADayALookReadsWholeWhateverTheMarkSays() async throws {
        let r = try await rig(S26N4Store("api", .apiKey))
        await r.adapter.useOutbox(queue: "fixture-queue")
        let mark = try #require(await r.adapter.changeMark())
        await r.adapter.wasCaptured(mark, now: 1_000)
        #expect(await r.adapter.holds(mark, now: 1_000 + CloudSecretsLogicalAdapter.wholeLookMs - 1))
        #expect(await r.adapter.holds(mark, now: 1_000 + CloudSecretsLogicalAdapter.wholeLookMs) == false)
        #expect(await r.adapter.holds(mark, now: 999) == false)                      // the clock went back: read
        await r.adapter.useOutbox(queue: nil)
        #expect(await r.adapter.changeMark() == nil)                                 // no known queue: read
    }

    @Test func oneRoundOfTheLookMakesThePageOnceAndReadsNothingThatDidNotMove() async throws {
        let client = try await CloudSecretsFixtureClient(server: CloudSecretsFixtureServer())
        let stores = [S26N4Store("api", .apiKey), S26N4Store("tasks", .taskConnection), S26N4Store("receiver", .receiver)]
        let pages = S26N4Counter(), outbox = S26N4Outbox()
        let graph = try BackendCloudSecretsGraph(recovery: client.coordinator, content: client.content, policy: client.policy,
            local: client.local, deviceId: client.device.deviceId, outbox: outbox, stores: stores,
            retainConflict: { _ in }, known: nil, restoreLocalStores: {}, localStanding: { .ready }, changed: { pages.add() })
        await graph.guardPresses { false }
        await graph.perform(.setup)
        let ids = ["api", "tasks", "receiver", "not-on-this-mac"]
        await graph.look(ids)
        var read: [Int] = []
        for store in stores { read.append(await store.captures) }
        let before = pages.count
        await graph.look(ids)
        #expect(pages.count == before + 1)                                           // was one page per kind
        for (index, store) in stores.enumerated() { #expect(await store.captures == read[index]) }
        await stores[1].set("one", "fixture-new-token")
        await graph.look(ids)
        #expect(await stores[1].captures == read[1] + 1)
        #expect(await stores[0].captures == read[0])
        #expect(await outbox.queued.filter { $0 == "one" }.count == 4)               // three first copies and the change
    }

    /// s65: the phones' list never shows key files (30 Dec: nor the browser's own data), so they are not read for it (before: read, then left out).
    @Test func theListForThePhonesDoesNotReadTheKeyFiles() async throws {
        let client = try await CloudSecretsFixtureClient(server: CloudSecretsFixtureServer())
        let files = S26N4Store(BackendCloudLooseKeyFiles.looseSourceId, .project), work = S26N4Store("instruction-secrets", .app)
        let browser = S26N4Store(BackendCloudBrowserData.source, .browserCookies)
        let graph = try BackendCloudSecretsGraph(recovery: client.coordinator, content: client.content, policy: client.policy,
            local: client.local, deviceId: client.device.deviceId, outbox: S26N4Outbox(), stores: [files, work, browser],
            retainConflict: { _ in }, known: nil, restoreLocalStores: {}, localStanding: { .ready })
        await graph.guardPresses { false }
        await graph.perform(.setup)
        let before = await files.captures + work.captures + browser.captures
        guard case .ready(_, let records, _, let failed) = await graph.shelfSealed() else { Issue.record("the key is here: ready"); return }
        #expect(records.isEmpty && failed.isEmpty)
        #expect(await files.captures + work.captures + browser.captures == before)
    }

    // MARK: Key files say it without being read

    /// 25 Dec (his Mac mini): Colima's SSH settings name "/dev/null", and no key file at all went to Cloud any more.
    @Test func anSSHLineThatNamesAPlaceOutsideHisFoldersNeverHoldsBackTheKeyFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("td-s29-" + UUID().uuidString.lowercased()).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("Home"), ssh = home.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        try Data("fixture-key".utf8).write(to: ssh.appendingPathComponent("id_ed25519"))
        try Data("Host vm\n  IdentityFile ~/.ssh/id_ed25519\n  UserKnownHostsFile /dev/null\n".utf8).write(to: ssh.appendingPathComponent("config"))
        let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home, segments: []), localPath: home.path)])
        let owner = BackendCloudLooseKeyFiles(stateRoot: root.appendingPathComponent("Data/project-secret-files"), paths: { paths },
            roots: { [ssh.path] }, requireWriter: {})
        await owner.use(keys: CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)),
                                                    local: SymmetricKey(data: Data(repeating: 9, count: 32))))
        let records = try await owner.capture()
        #expect(records.filter { $0.payload.raw["parent"].string == nil }.count == 2)
        let part = try #require(records.compactMap { $0.payload.raw["data"].string }.compactMap { Data(base64Encoded: $0) }
            .map { String(decoding: $0, as: UTF8.self) }.first { $0.contains("Host vm") })
        #expect(part.contains("UserKnownHostsFile /dev/null"))                    // as written
        #expect(!part.contains("~/.ssh/id_ed25519"))                             // his own key is still named portably
    }

    @Test func keyFilesSayWhetherAnyOfThemMoved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("td-s26n4-" + UUID().uuidString.lowercased()).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("Home"), keysFolder = home.appendingPathComponent("keys")
        try FileManager.default.createDirectory(at: keysFolder, withIntermediateDirectories: true)
        let one = keysFolder.appendingPathComponent("one.key")
        try Data("fixture-one".utf8).write(to: one)
        let clock = SealedClock()
        let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home, segments: []), localPath: home.path)])
        let owner = BackendCloudLooseKeyFiles(stateRoot: root.appendingPathComponent("Data/project-secret-files"), paths: { paths },
            roots: { [keysFolder.path] }, requireWriter: {}, now: { clock.now })
        #expect(try await owner.changeMark() == nil)                                 // no key yet: it cannot say
        await owner.use(keys: CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)),
                                                    local: SymmetricKey(data: Data(repeating: 9, count: 32))))
        #expect(try await owner.capture().isEmpty == false)
        let first = try #require(try await owner.changeMark())
        for _ in 0..<8 { _ = try await owner.capture() }                             // (a note written again would move the mark)
        #expect(try await owner.changeMark() == first)                               // a capture that found nothing new moves nothing

        // The same length, and even the old date put back: still seen.
        let date = try #require(try FileManager.default.attributesOfItem(atPath: one.path)[.modificationDate] as? Date)
        let file = try FileHandle(forWritingTo: one)
        try file.write(contentsOf: Data("fixture-two".utf8)); try file.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: one.path)
        let second = try #require(try await owner.changeMark())
        #expect(second != first)

        // A new key file, seen by the walk after its 10-minute gap (as before).
        try Data("fixture-new".utf8).write(to: keysFolder.appendingPathComponent("two.key"))
        clock.now += BackendCloudLooseKeyFiles.walkGap
        let third = try #require(try await owner.changeMark())
        #expect(third != second)
        // One gone.
        try FileManager.default.removeItem(at: one)
        #expect(try await owner.changeMark() != third)
    }
}

/// A saved-passwords source that can say whether it moved (fixture).
actor S26N4Store: CloudSecretsLogicalStore, CloudSecretsChangeMarking {
    nonisolated let sourceId: String
    nonisolated let inventoryRow = "I16"
    nonisolated let domain: CloudSecretsDomain
    private let says: Bool
    private(set) var captures = 0
    private var values = ["one": "fixture-value"], moves = 0, failing = false
    private var late: (String, String)?
    init(_ sourceId: String, _ domain: CloudSecretsDomain, says: Bool = true) { self.sourceId = sourceId; self.domain = domain; self.says = says }
    func set(_ id: String, _ value: String) { values[id] = value; moves += 1 }
    func fail(_ on: Bool) { failing = on }
    func changeDuringNextCapture(_ id: String, _ value: String) { late = (id, value) }
    func changeMark() -> String? { says ? String(moves) : nil }
    func capture() throws -> [CloudSecretRecord] {
        captures += 1
        if failing { throw CloudFailure.unavailable }
        let found = values.sorted { $0.key < $1.key }.map {
            CloudSecretRecord(sourceId: sourceId, recordId: $0.key, domain: domain.rawValue, payload: .init(.object([.init("token", .string($0.value))])))
        }
        if let late { self.late = nil; set(late.0, late.1) }
        return found
    }
    func validate(_ record: CloudSecretRecord) {}
    func merge(_ record: CloudSecretRecord) -> CloudApplyStatus { .alreadyPresent }
    func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) -> Bool { true }
}

/// The sync core's side: keeps what was queued, under a queue identity the test can change.
actor S26N4Outbox: CloudOutboxPort {
    private(set) var queued: [String] = []
    private var name = "fixture-queue"
    func rebuild() { name = "fixture-queue-rebuilt"; queued = [] }
    func outboxIdentity() async throws -> String { name }
    func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt {
        queued += operations.map(\.entityId)
        return .init(operationIds: operations.map(\.opId), queued: operations.count, bytes: 0, savedAt: CloudSecretsFixtureServer.now)
    }
    func register(adapter: any CloudDomainAdapter) async throws { _ = try await adapter.sourceInventory() }
    func coverage(sourceId: String) async throws -> CloudCoverage { throw CloudFailure.unavailable }
    func flush() async throws -> [CloudReceipt] { [] }
    func restoreProgress() async throws -> CloudRestoreProgress { throw CloudFailure.unavailable }
    func contextReady(projectId: String) async throws -> CloudContextReady { throw CloudFailure.unavailable }
    func bootstrap(_ snapshots: [CloudDomainSnapshot]) async throws -> CloudCheckpointReceipt { throw CloudFailure.unavailable }
    func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) async throws -> CloudCheckpointReceipt { throw CloudFailure.unavailable }
    func pull() async throws -> [CloudImportReceipt] { [] }
    func setPaused(_ paused: Bool) async throws {}
}

final class S26N4Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var held = 0
    var count: Int { lock.withLock { held } }
    func add() { lock.withLock { held += 1 } }
}
