import AppKit
import CryptoKit
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("Portable app records on a scratch second Mac", .serialized)
struct CloudPortableRecordsTests {
    private final class SavedSources: @unchecked Sendable {
        private let lock = NSLock()
        private var sources: Set<String> = []
        func insert(_ source: String) { lock.withLock { _ = sources.insert(source) } }
        var value: Set<String> { lock.withLock { sources } }
    }
    struct Fixture: Sendable {
        let root: URL
        init() throws {
            root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("scratch-portable-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        func url(_ path: String) -> URL { root.appendingPathComponent(path) }
        func write(_ path: String, _ bytes: Data) throws {
            let file = url(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: file, options: .atomic)
        }
        func mac(_ name: String, _ device: String) throws -> CloudLeanFixtureMac {
            let account = try CloudBrainAgentsAccount(subjectHash: CloudLeanFixture.subjectX, deviceID: device)
            let cloud = url(name + "/cloud")
            let store = try CloudBrainAgentsStore(directory: cloud.appendingPathComponent(account.subjectHash).appendingPathComponent("records"), account: account,
                clock: .init(read: { Int64(Date().timeIntervalSince1970 * 1000) }))
            return .init(root: url(name), device: device, subject: CloudLeanFixture.subjectX, account: account,
                store: store, origins: try .init(cloudFolder: cloud, account: CloudLeanFixture.subjectX), outbox: .init())
        }
        func close() { try? FileManager.default.removeItem(at: root) }
    }
    struct Side: Sendable {
        let mac: CloudLeanFixtureMac
        let registry: BackendPROJRegistry
        let custom: BackendCustomAgentsStore
        let dashboards: BackendDashboardStore
        let reports: BackendRoutines21Reports
        let adapters: [CloudBrainRecordAdapter]
        let portable: [BackendCloudPortableRecords]
        let sealed: [BackendCloudPortableSettingsStore]
        let files: BackendCloudBrainFiles
        let project: BackendCloudBrainProjectRoot
    }
    private func side(_ f: Fixture, _ name: String, _ device: String) async throws -> Side {
        let mac = try f.mac(name, device)
        let data = f.url(name + "/data")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let registry = BackendPROJRegistry(fileURL: data.appendingPathComponent("projects.registry.json"))
        let project = BackendCloudBrainProjectRoot(projectId: "deck", rootId: "primary", path: f.url(name + "/projects/Deck"))
        let dashboards = try BackendDashboardStore(userData: data, ownership: .exclusive)
        let reports = BackendRoutines21Reports(directory: data.appendingPathComponent("routine-reports"),
            delivery: .init(secrets: BackendConnectedTasksMemorySecrets()))
        let custom = try BackendCustomAgentsStore(dataDirectory: data, lookup: { _ in "/fixture/bin/tool" })
        let owner = BackendCloudLeanProjects(registry: registry)
        let extras: [BackendCloudPortableRecords] = [.dashboards(dashboards, projects: { [project] }), .routineReports(reports, projects: { [project] })]
        let portable = extras + [.customAgents(custom)]
        var sealed: [BackendCloudPortableSettingsStore] = []
        for item in portable {
            let store = item.sealedStore(stateRoot: f.url(name + "/sealed/" + item.source))
            await store.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)),
                local: SymmetricKey(data: Data(repeating: name == "A" ? 8 : 9, count: 32))))
            sealed.append(store)
        }
        let adapters = try [owner.adapter(store: mac.store, account: mac.account, origins: mac.origins)]
        let files = try BackendCloudBrainAppChats.adapter(dataRoot: data, hootRoot: data.appendingPathComponent("hoot"),
            deviceId: device, stateRoot: f.url(name + "/chat-cloud"))
        return .init(mac: mac, registry: registry, custom: custom, dashboards: dashboards, reports: reports, adapters: adapters, portable: portable, sealed: sealed, files: files, project: project)
    }
    @Test func liveShapeArrivesWithSourceOfflineAndThenSitsIdle() async throws {
        let f = try Fixture(); defer { f.close() }
        let clock = ContinuousClock(), start = clock.now
        let a = try await side(f, "A", CloudLeanFixture.deviceA), b = try await side(f, "B", CloudLeanFixture.deviceB)
        let savedSources = SavedSources()
        let cancelObservation = BackendCloudPortableChanges.observe { savedSources.insert($0) }
        defer { cancelObservation() }
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="))
        _ = try await a.registry.save(.init(id: "deck", name: "Deck", folders: [a.project.path.path], logo: "deck-picture.png"))
        try f.write("A/data/project-logos/deck-picture.png", png)
        for n in 0..<36 { try f.write("A/data/browser-screenshots/screen-\(n).png", png) }
        try await a.dashboards.save(projectPath: a.project.path.path,
            layout: .object([.init("widgets", .array([.object([.init("id", .string("work")), .init("type", .string("tasks")), .init("description", .string(String(repeating: "dashboard-work-", count: 8000)))])]))]))
        _ = try await a.custom.add(.object([.init("label", .string("My tool")), .init("command", .string("tool"))]))
        let routine = BackendRoutinesRoutine(id: "daily", name: "Daily", triggers: [.manual], folder: a.project.path.path, prompt: "Read only.")
        for n in 0..<12 {
            try await a.reports.postRun(.init(routine: routine, runId: "run-\(n)", cause: .manual(by: "fixture"), chain: []),
                outcome: .init(ok: true, output: n == 0 ? String(repeating: "long-report-", count: 8000) : "Saved report \(n)"))
        }
        // Installed report history also contains legacy absolute folder strings.
        let legacy = try await a.reports.arrivalB8ReadAll()["daily"] ?? []
        try f.write("A/data/routine-reports/daily-reports.json",
            NativeRPCValue.array(legacy.map { $0.setting("folder", .string(a.project.path.path)) }).encodedJSON())
        let source = try await CloudLeanFixture.start(a.adapters, on: a.mac)
        var sealed: [[CloudSecretRecord]] = []
        for store in a.sealed { sealed.append(try await store.capture()) }
        #expect(sealed[0].count > 4 && sealed[1].count > 4, "Large layouts and reports use existing sealed chunks")
        let files = try await CloudBrainFilesFixture.snapshot(a.files).operations
        let capture = clock.now
        cancelObservation()
        #expect(savedSources.value.isSuperset(of: ["custom-cli-agents", "dashboard-layouts", "routine-report-history"]),
            "Canonical source writes wake each existing sealed source")
        let target = try await CloudLeanFixture.start(b.adapters, on: b.mac)
        await source.activation.stop()
        try FileManager.default.removeItem(at: f.url("A/data"))
        for adapter in b.adapters { try await CloudLeanFixture.deliver(source.sent, from: a.mac.device, to: adapter) }
        for (index, parts) in sealed.enumerated() {
            for part in parts.reversed() { _ = try await b.sealed[index].merge(part) }
            for part in parts { #expect(try await b.sealed[index].verify(part, outcome: .applied)) }
        }
        _ = try await CloudBrainFilesFixture.apply(b.files, files, device: a.mac.device)
        let projects = try await b.registry.projects()
        let project = try #require(projects.first { $0.id == "deck" })
        #expect(project.logo == "deck-picture.png")
        // Exactly the path the project-tile consumer uses, decoded by the same native image reader.
        let picture = try #require(NSImage(contentsOf: f.url("B/data/project-logos/" + project.logo)))
        #expect(picture.isValid && picture.size.width > 0)
        #expect(try await b.dashboards.load(projectPath: b.project.path.path)["widgets"].elements?.count == 1)
        #expect(await b.custom.list().elements?.count == 1)
        let importedCLI = try #require(await b.custom.list().elements?.first)
        #expect(importedCLI["resolvedPath"].string == "")
        #expect(BackendCustomAgentsRules.entry(importedCLI)["verified"].string?.contains("another Mac") == true)
        let history = try await b.reports.reports("daily")
        #expect(history.count == 12)
        #expect(history.allSatisfy { $0["folder"].string == b.project.path.path })
        for n in 0..<36 { #expect(try Data(contentsOf: f.url("B/data/browser-screenshots/screen-\(n).png")) == png) }
        let placed = clock.now
        #expect(try await CloudLeanFixture.sync(target.activation, on: b.mac).isEmpty)
        #expect(try await b.files.reconcile().journaled == 0)
        for (index, before) in sealed.enumerated() {
            let after = try await b.sealed[index].capture()
            let unchanged = after == before
            #expect(unchanged, "An idle sealed capture changed source \(b.portable[index].source)")
        }
        let idle = clock.now
        print("PORTABLE_LIVE_SHAPE records=15 pictures=37 capture=\(start.duration(to: capture)) placement=\(capture.duration(to: placed)) idle=\(placed.duration(to: idle)) newRecords=0")
        await target.activation.stop()
    }
    @Test func localChangeAfterCaptureIsRefusedInsideEachOwner() async throws {
        let f = try Fixture(); defer { f.close() }
        let b = try await side(f, "B", CloudLeanFixture.deviceB)
        let old: NativeRPCValue = .object([.init("widgets", .array([]))])
        try await b.dashboards.save(projectPath: b.project.path.path, layout: old)
        let newer = old.setting("title", .string("New local choice"))
        try await b.dashboards.save(projectPath: b.project.path.path, layout: newer)
        await #expect(throws: CloudFailure.versionChanged) {
            try await b.dashboards.cloudPortableWrite(projectPath: b.project.path.path, value: old, expecting: old)
        }
        #expect(try await b.dashboards.load(projectPath: b.project.path.path)["title"].string == "New local choice")
        _ = try await b.custom.add(.object([.init("label", .string("Local tool")), .init("command", .string("tool"))]))
        let current = try #require(await b.custom.cloudPortableRecords().first)
        await #expect(throws: CloudFailure.versionChanged) {
            try await b.custom.cloudPortableWrite(current.key, value: current.value, expecting: nil)
        }
        #expect(await b.custom.list().elements?.count == 1)
        await #expect(throws: CloudFailure.gateClosed) {
            try await b.dashboards.cloudPortableWrite(projectPath: b.project.path.path, value: old, expecting: newer,
                requiringWriter: { throw CloudFailure.gateClosed })
        }
        await #expect(throws: CloudFailure.gateClosed) {
            try await b.custom.cloudPortableWrite(current.key, value: current.value, expecting: current.value,
                requiringWriter: { throw CloudFailure.gateClosed })
        }
        #expect(try await b.dashboards.load(projectPath: b.project.path.path)["title"].string == "New local choice")
    }

    @Test func sealedItemsKeepNewerLocalLayoutWhileOtherItemsArrive() async throws {
        let f = try Fixture(); defer { f.close() }
        let a = try await side(f, "A", CloudLeanFixture.deviceA), b = try await side(f, "B", CloudLeanFixture.deviceB)
        let old: NativeRPCValue = .object([.init("widgets", .array([])), .init("title", .string("Old source"))])
        try await a.dashboards.save(projectPath: a.project.path.path, layout: old)
        let source = try await a.portable[0].snapshot()
        let local = old.setting("title", .string("New local choice"))
        try await Task.sleep(for: .milliseconds(5))
        try await b.dashboards.save(projectPath: b.project.path.path, layout: local)
        #expect(try await b.portable[0].apply(source) == .alreadyPresent, "Newer here is not a conflict copy (C21)")
        #expect(try await b.dashboards.load(projectPath: b.project.path.path)["title"].string == "New local choice")
        _ = try await a.custom.add(.object([.init("label", .string("Source tool")), .init("command", .string("tool"))]))
        _ = try await b.custom.add(.object([.init("label", .string("Local tool")), .init("command", .string("local-tool"))]))
        #expect(try await b.portable[2].apply(a.portable[2].snapshot()) == .applied)
        #expect(await b.custom.list().elements?.count == 2)
    }

    @Test func handRemovalIsRememberedAfterOwnerRestart() async throws {
        let f = try Fixture(); defer { f.close() }
        let b = try await side(f, "B", CloudLeanFixture.deviceB)
        _ = try await b.custom.add(.object([.init("label", .string("Remember me")), .init("command", .string("tool"))]))
        let first = BackendCloudPortableRecords.customAgents(b.custom)
        try await first.prepare(f.url("B/restarted-marks"))
        let bytes = try await first.snapshot()
        // By hand: the saved file is edited outside the app (delete rule 1, this Mac only).
        try Data("{\"version\":1,\"agents\":[]}\n".utf8).write(to: b.custom.file, options: .atomic)
        let handEdited = try BackendCustomAgentsStore(dataDirectory: f.url("B/data"), lookup: { _ in "/fixture/bin/tool" })
        let seen = BackendCloudPortableRecords.customAgents(handEdited)
        try await seen.prepare(f.url("B/restarted-marks"))
        _ = try await seen.snapshot()
        let restarted = BackendCloudPortableRecords.customAgents(handEdited)
        try await restarted.prepare(f.url("B/restarted-marks"))
        #expect(try await restarted.apply(bytes) == .alreadyPresent)
        #expect(await handEdited.list().elements?.isEmpty == true)
    }

    private func dashboardStore(_ f: Fixture, _ name: String) throws -> BackendDashboardStore {
        try BackendDashboardStore(userData: f.url(name + "/data"), ownership: .exclusive)
    }
    private func layout(_ title: String) -> NativeRPCValue { .object([.init("widgets", .array([])), .init("title", .string(title))]) }

    /// C17/C68: a layout whose project folder is not on this Mac waits alone; the others arrive.
    @Test func oneDashboardWaitingForItsFolderDoesNotHoldBackTheOthers() async throws {
        let f = try Fixture(); defer { f.close() }
        let a = try dashboardStore(f, "A"), b = try dashboardStore(f, "B")
        let early = BackendCloudBrainProjectRoot(projectId: "alpha", rootId: "primary", path: f.url("A/projects/Alpha"))
        let late = BackendCloudBrainProjectRoot(projectId: "zulu", rootId: "primary", path: f.url("A/projects/Zulu"))
        let lateHere = BackendCloudBrainProjectRoot(projectId: "zulu", rootId: "primary", path: f.url("B/projects/Zulu"))
        for project in [early, late] { try await a.save(projectPath: project.path.path, layout: layout(project.projectId)) }
        let source = BackendCloudPortableRecords.dashboards(a, projects: { [early, late] })
        let target = BackendCloudPortableRecords.dashboards(b, projects: { [lateHere] })
        let document = try await source.snapshot()
        await #expect(throws: CloudRecordRefusal.self) { try await target.apply(document) }
        #expect(try await b.load(projectPath: lateHere.path.path)["title"].string == "zulu")
    }

    /// C18: a layout's age is when it was edited, never its file date.
    @Test func layoutAgeIsItsEditTimeNotTheFileDate() async throws {
        let f = try Fixture(); defer { f.close() }
        let a = try dashboardStore(f, "A"), b = try dashboardStore(f, "B")
        let here = BackendCloudBrainProjectRoot(projectId: "deck", rootId: "primary", path: f.url("A/projects/Deck"))
        let there = BackendCloudBrainProjectRoot(projectId: "deck", rootId: "primary", path: f.url("B/projects/Deck"))
        try await a.save(projectPath: here.path.path, layout: layout("Old on A"))
        try await Task.sleep(for: .milliseconds(5))
        try await b.save(projectPath: there.path.path, layout: layout("Newer on B"))
        // A copy, restore or history receipt moves A's file date past B's edit.
        let files = try FileManager.default.contentsOfDirectory(at: f.url("A/data/dashboards"), includingPropertiesForKeys: nil)
        for file in files { try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)], ofItemAtPath: file.path) }
        let left = BackendCloudPortableRecords.dashboards(a, projects: { [here] })
        let right = BackendCloudPortableRecords.dashboards(b, projects: { [there] })
        #expect(try await right.apply(left.snapshot()) == .alreadyPresent)
        #expect(try await b.load(projectPath: there.path.path)["title"].string == "Newer on B")
        #expect(try await left.apply(right.snapshot()) == .applied)
        #expect(try await a.load(projectPath: here.path.path)["title"].string == "Newer on B")
        let ages = try await (a.cloudPortableEntries(projects: [here])["deck/primary"]?["at"].number, b.cloudPortableEntries(projects: [there])["deck/primary"]?["at"].number)
        #expect(ages.0 != nil && ages.0 == ages.1, "The edit time travels with the layout")
        #expect(try await a.load(projectPath: here.path.path)["_portableEditedAt"].isNullish, "The edit time stays out of the layout the page sees")
    }

    /// C22/C67: removing inside the app (the button or an AI's tool) removes on every Mac and is not brought back.
    @Test func removalInsideTheAppTravelsEverywhereAndIsNotBroughtBack() async throws {
        let f = try Fixture(); defer { f.close() }
        let a = try await side(f, "A", CloudLeanFixture.deviceA), b = try await side(f, "B", CloudLeanFixture.deviceB)
        _ = try await a.custom.add(.object([.init("label", .string("Shared tool")), .init("command", .string("tool"))]))
        #expect(try await b.portable[2].apply(a.portable[2].snapshot()) == .applied)
        let olderFromB = try await b.portable[2].snapshot()
        let id = try #require(await a.custom.cloudPortableRecords().keys.first)
        #expect(try await a.custom.remove(id))
        #expect(try await b.portable[2].apply(a.portable[2].snapshot()) == .applied)
        #expect(await b.custom.get(id) == nil)
        #expect(try await a.portable[2].apply(olderFromB) == .alreadyPresent)
        #expect(await a.custom.get(id) == nil, "An older copy from the other Mac does not bring it back")
        try await a.dashboards.save(projectPath: a.project.path.path, layout: layout("Shared layout"))
        #expect(try await b.portable[0].apply(a.portable[0].snapshot()) == .applied)
        try await a.dashboards.clear(projectPath: a.project.path.path)
        #expect(try await b.portable[0].apply(a.portable[0].snapshot()) == .applied)
        #expect(try await b.dashboards.load(projectPath: b.project.path.path).isNullish)
    }

    @Test func connectedTaskSettingsUseTheirReleasedOwnerAndKeepCredentialsSeparate() async throws {
        let f = try Fixture(); defer { f.close() }
        let clock = ContinuousClock(), started = clock.now
        let a = try f.mac("A", CloudLeanFixture.deviceA), b = try f.mac("B", CloudLeanFixture.deviceB)
        func connected(_ mac: CloudLeanFixtureMac) async throws -> (BackendConnectedTasksService, BackendCloudKindsTasks, CloudBrainRecordAdapter, BackendConnectedTasksMemorySecrets) {
            let tokens = BackendConnectedTasksMemorySecrets()
            let service = BackendConnectedTasksService(persistence: try .init(directory: mac.root.appendingPathComponent("connected"), ownership: .exclusive),
                secrets: tokens, agents: .init(create: { _ in "" }, outcome: { _ in nil }, agent: { _ in nil }))
            try await service.start()
            let tasks = BackendTaskStore(persistence: try .init(directory: mac.root.appendingPathComponent("remote"), ownership: .exclusive))
            try await tasks.start()
            let kept = try BackendCloudKindsKept(file: mac.root.appendingPathComponent("kept/values.json"), now: { 1_000 })
            let owner = BackendCloudKindsTasks(store: tasks, projects: { [] }, kept: kept, settle: .init(quiet: 0, now: { 0 }))
            owner.configureDeleteRule(gate: { true }, macNames: { $0 })
            await owner.setConnectedSystems(service, links: nil)
            return (service, owner, try owner.adapter(store: mac.store, account: mac.account, origins: mac.origins), tokens)
        }
        let left = try await connected(a), right = try await connected(b)
        let id = "cts-0123456789", token = UUID().uuidString
        try left.3.write(id, token: token)
        try await left.0.cloudPutConnection(.object([.init("id", .string(id)), .init("name", .string("Tracker")),
            .init("url", .string("https://tasks.example.test/mcp")), .init("enabled", .bool(true)),
            .init("changes", .string("ask")), .init("markDone", .bool(false)), .init("createdAt", .number(1))]))
        let source = try await CloudLeanFixture.start([left.2], on: a)
        let capturedConnection = source.sent.contains {
            $0.domain == BackendCloudKindsTasks.domain && $0.entityId == BackendCloudKindsTasks.systemKind.entity(id)
        }
        #expect(capturedConnection, "The source must capture its connection settings before placement is checked")
        let destination = try await CloudLeanFixture.start([right.2], on: b)
        let ordinaryContainsCredential = CloudLeanFixture.text(source.sent).contains(token)
        #expect(!ordinaryContainsCredential)
        try await CloudLeanFixture.deliver(source.sent, from: a.device, to: right.2)
        let rows = try await right.0.cloudConnectionRows()
        #expect(rows.count == 1 && rows.first?["name"].string == "Tracker")
        #expect(rows.first?["changes"].string == "ask" && rows.first?["markDone"].bool == false)
        let absentBeforeProtectedOwner = try right.3.read(id) == nil
        #expect(absentBeforeProtectedOwner)
        let protectedSource = BackendCloudSecretsTaskStore(sourceId: "tasks", tokens: left.3,
            connectionIds: { try await left.0.cloudConnectionIDs() }, insertIfAbsent: { id, value in try await left.0.cloudInsertTokenIfAbsent(id, value) })
        let protectedDestination = BackendCloudSecretsTaskStore(sourceId: "tasks", tokens: right.3,
            connectionIds: { try await right.0.cloudConnectionIDs() }, insertIfAbsent: { id, value in try await right.0.cloudInsertTokenIfAbsent(id, value) })
        let records = try await protectedSource.capture()
        #expect(records.count == 1 && records.first?.domain == CloudSecretsDomain.taskConnection.rawValue)
        _ = try await protectedDestination.merge(try #require(records.first))
        let protectedValueArrived = try right.3.read(id) == token
        #expect(protectedValueArrived)
        print("Connected task settings live-shape: systems=1, separateProtectedCredential=1, placement=\(started.duration(to: clock.now))")
        await source.activation.stop(); await destination.activation.stop()
    }
}
