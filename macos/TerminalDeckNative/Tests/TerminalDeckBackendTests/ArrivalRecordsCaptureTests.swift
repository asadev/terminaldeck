import Foundation
import SQLite3
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Production factories only: no test supplies BackendArrivalRecords.Capture. All owners, ledgers,
/// marks, keeper bytes and databases are synthetic and live under this worktree's scratch directory.
@Suite("ArrivalRecordsCaptureTests")
struct ArrivalRecordsCaptureTests {
  private let device = "10000000-0000-4000-8000-000000000001"
  private let otherDevice = "10000000-0000-4000-8000-000000000002"
  private let subject = String(repeating: "d", count: 64)

  private func scratch() throws -> URL {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent(".arrival-records-capture-scratch/" + UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }
  private func account(_ id: String) throws -> CloudBrainAgentsAccount { try .init(subjectHash: subject, deviceID: id) }
  private func cut() -> CloudSnapshotCut { .init(snapshotId: UUID().uuidString.lowercased(), at: 1_800_000_000_000, watermarks: [:]) }
  private func collect(_ source: BackendArrivalRecords.Source) async throws -> [ArrivalEntry] {
    var entries: [ArrivalEntry] = []
    var covered = 0
    var coveredBytes: Int64 = 0
    for try await page in await source.pages(cut: cut()) {
      entries += page.entries
      for coverage in page.coverage {
        #expect(coverage.complete)
        covered += coverage.items
        coveredBytes += coverage.bytes
      }
    }
    #expect(covered == entries.count, "Every held revision, including older versions and parts, is counted")
    #expect(coveredBytes == entries.reduce(Int64(0)) { $0 + $1.rawBytes.value })
    return entries
  }
  private func operations(_ entries: [ArrivalEntry]) throws -> [CloudOperation] {
    try entries.map { try JSONDecoder().decode(CloudOperation.self, from: CloudWire.canonical(CloudValue($0.payload.raw["legacyOperation"]))) }
  }
  private func contains(_ held: [ArrivalEntry], originals: [CloudOperation]) throws {
    let exported = try operations(held)
    for original in originals where original.kind != .archive {
      #expect(exported.contains(original), "Keep the original id, payload, parents, author and time")
    }
  }
  private func agent(_ id: String, name: String? = nil) -> NativeRPCValue {
    .object([.init("id", .string(id)), .init("name", .string(name ?? id)), .init("provider", .string("claude")),
      .init("instructions", .string("Read the synthetic project history."))])
  }
  private func task(_ id: String, title: String) -> NativeRPCValue {
    .object([.init("id", .string("local:" + id)), .init("keyId", .string("local")), .init("externalTaskId", .string(id)),
      .init("local", .bool(true)), .init("title", .string(title)), .init("project", .string("")),
      .init("process", .string("stopped")), .init("stopped", .bool(true)),
      .init("assignee", .object([.init("kind", .string("none"))]))])
  }
  private func taskSource(_ owner: BackendTaskStore, device: String) throws -> BackendArrivalRecords.Source {
    try BackendArrivalRecords.tasks(owner: owner, account: account(device), projects: nil, keyEpoch: 1,
      links: { operation in
        .init(comments: CloudValue(operation.payload.raw["record"]["detail"]["comments"].elements == nil
          ? .array([]) : operation.payload.raw["record"]["detail"]["comments"]),
          attachments: ["task-attachment"], runHistory: ["task-run-history"])
      }, place: { _, _ in true })
  }

  @Test func defaultSeatsCaptureAll22CurrentRetainedBinnedAndImportedRecords() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let a = try BackendTaskConfiguration(persistence: .init(directory: root.appendingPathComponent("a"), ownership: .exclusive))
    let b = try BackendTaskConfiguration(persistence: .init(directory: root.appendingPathComponent("b"), ownership: .exclusive))
    try await a.start(); try await b.start()
    for index in 0..<22 { _ = try await a.saveAgent(agent("seat-" + String(index))) }
    let source = try BackendArrivalRecords.seats(owner: a, account: account(device), keyEpoch: 1)
    let before = try await collect(source)
    #expect(Set(before.filter { $0.payload.raw["value"]["kind"].string == "agent" }.map(\.recordId)).count == 22)
    _ = try await a.saveAgent(agent("seat-0", name: "A newer card"))
    try await a.removeAgent("seat-21", deletedBy: .init(by: .person, mac: device, macName: "Fixture Mac", at: 1_800_000_000_000, group: UUID().uuidString.lowercased()))
    let all = try await a.cloudAgentVersions()
    if let last = all.last { try await a.cloudAgentSaveCursor(last.opId) }
    let held = try await collect(source)
    try contains(held, originals: operations(before))
    try contains(held, originals: all)
    #expect(held.contains { $0.recordId == "agent:seat-21" }, "The removed seat's retained content stays held")
    #expect(try a.recordDeletes.binRows(kind: "agent").contains { $0.item.id == "agent:seat-21" })

    try await b.cloudAttach(account(otherDevice))
    _ = try await b.cloudAgentImport(all)
    let imported = try await collect(BackendArrivalRecords.seats(owner: b, account: account(otherDevice), keyEpoch: 1))
    try contains(imported, originals: all)
    #expect(imported.contains { $0.originDeviceId == device })
  }

  @Test func defaultTasksCaptureCurrentTrashOlderVersionsImportedRunsAndLinks() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let a = BackendTaskStore(persistence: try .init(directory: root.appendingPathComponent("a"), ownership: .exclusive))
    let b = BackendTaskStore(persistence: try .init(directory: root.appendingPathComponent("b"), ownership: .exclusive))
    try await a.start(); try await b.start()
    _ = try await a.put(task("one", title: "First version"), now: true)
    _ = try await a.put(task("binned", title: "Keep in Trash"), now: true)
    let source = try taskSource(a, device: device)
    let first = try await collect(source)
    _ = try await a.put(task("one", title: "Current version"), now: true)
    try await a.moveToTrash("local:binned", deletedBy: .init(by: .person, mac: device, macName: "Fixture Mac", at: 1_800_000_000_000, group: UUID().uuidString.lowercased()))
    try await a.putAgentRun(.object([.init("id", .string("past-run")), .init("agent_id", .string("seat-0")),
      .init("session_id", .string("past-session")), .init("started_at", .number(1_799_999_999_000)), .init("ended_at", .number(1_799_999_999_500))]))
    let all = try await a.cloudTaskVersions()
    if let last = all.last { try await a.cloudTaskSaveCursor(last.opId) }
    let held = try await collect(source)
    try contains(held, originals: operations(first))
    try contains(held, originals: all)
    #expect(held.contains { $0.payload.raw["value"]["place"].string == "trash" })
    #expect(held.contains { $0.payload.raw["value"]["kind"].string == "run" })
    #expect(held.allSatisfy { $0.payload.raw["attachments"].elements?.first?.string == "task-attachment"
      && $0.payload.raw["runHistory"].elements?.first?.string == "task-run-history" })

    try await b.cloudAttach(account(otherDevice))
    _ = try await b.cloudTaskImport(all)
    try contains(try await collect(taskSource(b, device: otherDevice)), originals: all)
    #expect(try await b.all(includeTrash: true).allSatisfy { $0.sessionID == nil && $0.process != "running" })
  }

  private func settingRevision(_ entity: String, key: String, value: NativeRPCValue, id: String,
    device: String, time: Int64, parents: [String] = []) -> CloudBrainMergeRevision {
    .init(node: .init(opId: id, parents: parents, device: device, time: time, baseline: false),
      version: .init(table: 1, minTable: 1, baseline: false, fields: ["key": .string(key), "value": value],
        stamps: ["key": .init(time: 1, op: id), "value": .init(time: time, op: id)]))
  }
  private func settings(_ root: URL) throws -> (BackendCloudKindsSettings, CloudBrainAgentsStore, CloudBrainRecordOrigins) {
    let folder = root.appendingPathComponent("cloud")
    let store = try CloudBrainAgentsStore(directory: folder.appendingPathComponent(subject + "/kinds"),
      account: account(device), clock: .service { 1_800_000_000_000 })
    let origins = try CloudBrainRecordOrigins(cloudFolder: folder, account: subject, fileName: "kinds-origins.json")
    let app = BackendAppSettingsStore(userData: root.appendingPathComponent("data"), writable: true)
    let owner = BackendCloudKindsSettings(appSettings: app, state: nil, records: store)
    return (owner, store, origins)
  }

  @Test func defaultSettingsCaptureOwnHandedRetainedAndImportedFieldStamps() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let (owner, store, origins) = try settings(root)
    let entity = "setting:appearance.terminalFontSize"
    let key = try CloudBrainRecordKey(domain: "settings", entity: entity)
    let old = try #require(try store.capture(key, local: .object([.init("key", .string("appearance.terminalFontSize")), .init("value", .number(14))]),
      table: CloudBrainMergeTables.setting, opId: UUID().uuidString.lowercased(), device: device))
    let current = try #require(try store.capture(key, local: .object([.init("key", .string("appearance.terminalFontSize")), .init("value", .number(18))]),
      table: CloudBrainMergeTables.setting, opId: UUID().uuidString.lowercased(), device: device))
    try store.markHanded([current.opId])
    let remoteEntity = "setting:notifications.soundName"
    let remote = settingRevision(remoteEntity, key: "notifications.soundName", value: .string("Glass"),
      id: UUID().uuidString.lowercased(), device: otherDevice, time: 500)
    try store.receive(CloudBrainRecordKey(domain: "settings", entity: remoteEntity), [remote], table: CloudBrainMergeTables.setting)
    let source = try BackendArrivalRecords.settings(owner: owner, store: store, account: account(device), origins: origins, keyEpoch: 1)
    let held = try await collect(source)
    #expect(Set(held.map(\.versionId)).isSuperset(of: [old.opId, current.opId, remote.opId]))
    let imported = try #require(held.first { $0.versionId == remote.opId })
    #expect(imported.originDeviceId == otherDevice && imported.modifiedAt == 500)
    #expect(try operations([imported]).first?.payload.raw == remote.version.payload())
    #expect(imported.payload.raw["value"].string == "Glass")
    #expect(imported.payload.raw["changedAt"].number == 500)
    #expect(held.filter { $0.recordId == entity }.count == 2)
    #expect(try store.graph(key).nodes.count == 2, "Capture must not manufacture another revision from an empty local source")
  }

  @Test func importedProjectSettingsKeepTheirProjectAndOriginalRevision() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let (owner, store, origins) = try settings(root)
    let entity = "project-setting:fixture-project/appearance.terminalFontSize"
    let revision = settingRevision(entity, key: "fixture-project/appearance.terminalFontSize", value: .number(18),
      id: UUID().uuidString.lowercased(), device: otherDevice, time: 100)
    try store.receive(CloudBrainRecordKey(domain: "settings", entity: entity), [revision], table: CloudBrainMergeTables.setting)
    let held = try await collect(BackendArrivalRecords.settings(owner: owner, store: store, account: account(device), origins: origins, keyEpoch: 1))
    let entry = try #require(held.first { $0.versionId == revision.opId })
    #expect(entry.projectId == "fixture-project")
    #expect(entry.payload.raw["scope"].string == "project")
    #expect(entry.payload.raw["key"].string == "appearance.terminalFontSize")
    #expect(try operations([entry]).first?.payload.raw == revision.version.payload())
    #expect(entry.payload.raw["value"].number == 18)
  }

  @Test func defaultSettingsRefusesPrunedUnknownAndUnreadableStores() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let (owner, store, origins) = try settings(root)
    let entity = "setting:appearance.terminalFontSize"
    let key = try CloudBrainRecordKey(domain: "settings", entity: entity)
    let old = try #require(try store.capture(key, local: .object([.init("key", .string("appearance.terminalFontSize")), .init("value", .number(14))]),
      table: CloudBrainMergeTables.setting, opId: UUID().uuidString.lowercased(), device: device))
    try store.markHanded([old.opId])
    _ = try store.capture(key, local: .object([.init("key", .string("appearance.terminalFontSize")), .init("value", .number(18))]),
      table: CloudBrainMergeTables.setting, opId: UUID().uuidString.lowercased(), device: device)
    let source = try BackendArrivalRecords.settings(owner: owner, store: store, account: account(device), origins: origins, keyEpoch: 1)
    await #expect(throws: CloudFailure.unavailable) { _ = try await collect(source) }
    // An unreadable database is not an empty record store. Move only this fixture's private file.
    let aside = store.file.appendingPathExtension("fixture-moved")
    try FileManager.default.moveItem(at: store.file, to: aside)
    await #expect(throws: (any Error).self) { _ = try await collect(source) }
  }

  @Test func defaultFieldMergeSeatsCaptureCurrentRetainedBinAndImportedRecords() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let (_, store, origins) = try settings(root)
    let config = try BackendTaskConfiguration(persistence: .init(directory: root.appendingPathComponent("remote"), ownership: .exclusive))
    try await config.start()
    _ = try await config.saveAgent(agent("reviewer"))
    let owner = BackendCloudLeanAgents(config: config, firstArrivalConfirmed: { true }, fullAccess: { true }, projects: { [] })
    let adapter = try owner.adapter(store: store, account: account(device), origins: origins)
    _ = try await adapter.captureLocal()
    let before = try store.ownUnhanded(domain: "agents", limit: 256)
    _ = try await config.saveAgent(agent("reviewer", name: "A newer reviewer"))
    _ = try await adapter.captureLocal()
    try await config.removeAgent("reviewer", deletedBy: .init(by: .person, mac: device, macName: "Fixture Mac", at: 1_800_000_000_000, group: UUID().uuidString.lowercased()))
    _ = try await adapter.captureLocal()
    let remoteID = UUID().uuidString.lowercased()
    let remote = CloudBrainMergeRevision(node: .init(opId: remoteID, parents: [], device: otherDevice, time: 700, baseline: false),
      version: .init(table: 1, minTable: 1, baseline: false,
        fields: ["id": .string("remote"), "name": .string("Imported seat")],
        stamps: ["id": .init(time: 700, op: remoteID), "name": .init(time: 700, op: remoteID)]))
    try store.receive(CloudBrainRecordKey(domain: "agents", entity: "agent:remote"), [remote], table: BackendCloudLeanAgents.agentKind.table)
    let held = try await collect(BackendArrivalRecords.seats(owner: owner, store: store, account: account(device), origins: origins, keyEpoch: 1))
    #expect(Set(held.map(\.versionId)).isSuperset(of: before.map { $0.revision.opId } + [remoteID]))
    #expect(held.contains { $0.recordId == "agent:reviewer" && $0.payload.raw["value"]["fields"][CloudBrainMerge.existsField].bool == false })
    #expect(held.first { $0.versionId == remoteID }?.originDeviceId == otherDevice)
    #expect(try config.recordDeletes.binRows(kind: "agent").contains { $0.item.id == "agent:reviewer" })
  }

  @Test func defaultFieldMergeTasksCaptureCurrentTrashRetainedAndImportedRecords() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let (_, store, origins) = try settings(root)
    let tasks = BackendTaskStore(persistence: try .init(directory: root.appendingPathComponent("remote"), ownership: .exclusive))
    try await tasks.start()
    _ = try await tasks.put(task("one", title: "Earlier task"), now: true)
    let owner = BackendCloudKindsTasks(store: tasks, projects: { [] })
    let adapter = try owner.adapter(store: store, account: account(device), origins: origins)
    _ = try await adapter.captureLocal()
    let before = try store.ownUnhanded(domain: "tasks", limit: 256)
    _ = try await tasks.put(task("one", title: "Current task"), now: true)
    _ = try await adapter.captureLocal()
    try await tasks.moveToTrash("local:one", deletedBy: .init(by: .person, mac: device, macName: "Fixture Mac", at: 1_800_000_000_000, group: UUID().uuidString.lowercased()))
    _ = try await adapter.captureLocal()
    let remoteID = UUID().uuidString.lowercased()
    let remote = CloudBrainMergeRevision(node: .init(opId: remoteID, parents: [], device: otherDevice, time: 900, baseline: false),
      version: .init(table: 1, minTable: 1, baseline: false,
        fields: ["id": .string("local:remote"), "title": .string("Imported task"), "place": .string("list")],
        stamps: ["id": .init(time: 900, op: remoteID), "title": .init(time: 900, op: remoteID), "place": .init(time: 900, op: remoteID)]))
    try store.receive(CloudBrainRecordKey(domain: "tasks", entity: "task:local:remote"), [remote], table: BackendCloudKindsTasks.table)
    let source = try BackendArrivalRecords.tasks(owner: owner, store: store, account: account(device), origins: origins,
      keyEpoch: 1, links: { _ in .init(comments: CloudValue(.array([])), attachments: ["attachment"], runHistory: ["history"]) }, place: { _, _ in true })
    let held = try await collect(source)
    #expect(Set(held.map(\.versionId)).isSuperset(of: before.map { $0.revision.opId } + [remoteID]))
    #expect(held.contains { $0.recordId == "task:local:one" && $0.payload.raw["value"]["fields"]["place"].string == "trash" })
    #expect(held.first { $0.versionId == remoteID }?.originDeviceId == otherDevice)
    #expect(try await tasks.all(includeTrash: true).allSatisfy { $0.sessionID == nil })
  }

  @Test func revokedLifetimeRefusesTheRealSeatWriterWithoutPartialRecords() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let donor = try BackendTaskConfiguration(persistence: .init(directory: root.appendingPathComponent("donor"), ownership: .exclusive))
    let target = try BackendTaskConfiguration(persistence: .init(directory: root.appendingPathComponent("target"), ownership: .exclusive))
    try await donor.start(); try await target.start()
    _ = try await donor.saveAgent(agent("lifetime-seat"))
    let incoming = try #require(try await collect(BackendArrivalRecords.seats(owner: donor, account: account(device), keyEpoch: 1)).first)
    let source = try BackendArrivalRecords.seats(owner: target, account: account(otherDevice), keyEpoch: 1)
    let lifetime = CloudArrivalWriteLifetime()
    lifetime.invalidate()
    await #expect(throws: CancellationError.self) {
      _ = try await source.apply(incoming, origin: .init(deviceId: self.device, sequence: .zero), lifetime: lifetime)
    }
    #expect(try await target.cloudAgentVersions().isEmpty)
    let arbitrary = try BackendArrivalRecords.seats(adapter: source.adapter, keyEpoch: 1)
    await #expect(throws: ArrivalReceiveFailure.unsupportedPlacement) {
      _ = try await arbitrary.apply(incoming, origin: .init(deviceId: self.device, sequence: .zero), lifetime: CloudArrivalWriteLifetime())
    }
  }

  @Test func revokedAccountCannotEnterTheFieldMergedSeatWriter() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let owner = try BackendTaskConfiguration(persistence: .init(directory: root, ownership: .exclusive))
    try await owner.start()
    _ = try await owner.saveAgent(agent("field-seat", name: "Before"))
    let before = try await owner.cloudLeanRoster()
    let lifetime = CloudArrivalWriteLifetime()
    lifetime.invalidate()
    await #expect(throws: CancellationError.self) {
      try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
        try await owner.cloudLeanWrite(row: self.agent("field-seat", name: "Wrong account"), instructionsFor: nil, text: "")
      }
    }
    let after = try await owner.cloudLeanRoster()
    #expect(after.map(\.row) == before.map(\.row))
    #expect(after.map(\.instructions) == before.map(\.instructions))
  }

  private actor WritePause {
    var entered = false
    var waiter: CheckedContinuation<Void, Never>?
    var reader: CheckedContinuation<Void, Never>?
    func pause() async {
      entered = true; reader?.resume(); reader = nil
      await withCheckedContinuation { waiter = $0 }
    }
    func wait() async {
      if entered { return }
      await withCheckedContinuation { reader = $0 }
    }
    func release() { waiter?.resume(); waiter = nil }
  }

  @Test func accountRevokedWhileSettingsWriterAwaitsLeavesTheSettingUnchanged() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let app = BackendAppSettingsStore(userData: root, writable: true)
    _ = try await app.patch(.object([.init("appearance.terminalFontSize", .number(14))]))
    let pause = WritePause(), lifetime = CloudArrivalWriteLifetime()
    let owner = BackendCloudKindsSettings(appSettings: app, state: nil, newKindsOpen: { await pause.pause(); return false })
    let work = Task {
      try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
        try await owner.cloudWrite(entity: "setting:appearance.terminalFontSize",
          value: .object([.init("key", .string("appearance.terminalFontSize")), .init("value", .number(18))]),
          expecting: .object([.init("key", .string("appearance.terminalFontSize")), .init("value", .number(14))]))
      }
    }
    await pause.wait()
    lifetime.invalidate()
    await pause.release()
    await #expect(throws: CancellationError.self) { try await work.value }
    #expect(await app.value("appearance.terminalFontSize").number == 14)
  }

  @Test func memoryWriterLifetimeRevokedBeforeItsActorTurnWritesNoIncomingPart() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let aRoot = root.appendingPathComponent("donor"), bRoot = root.appendingPathComponent("target")
    let (donor, donorSnapshots) = try await memory(aRoot, device: device)
    let (target, snapshots) = try await memory(bRoot, device: otherDevice)
    let path = "hoot/notes/lifetime.md"
    try write(aRoot, path: path, text: "# Account-bound memory\n")
    try await donor.cloudCaptureChangedFiles(paths: [path])
    let incoming = try #require(try await collect(BackendArrivalRecords.memory(store: donor, deviceId: device,
      row: "I01", snapshotRoot: donorSnapshots, keyEpoch: 1)).first)
    let source = try BackendArrivalRecords.memory(store: target, deviceId: otherDevice, row: "I01", snapshotRoot: snapshots, keyEpoch: 1)
    let before = try await collect(source)
    let lifetime = CloudArrivalWriteLifetime()
    lifetime.invalidate()
    await #expect(throws: CancellationError.self) {
      _ = try await source.apply(incoming, origin: .init(deviceId: self.device, sequence: .zero), lifetime: lifetime)
    }
    #expect(!FileManager.default.fileExists(atPath: bRoot.appendingPathComponent("Memory/" + path).path))
    #expect(try await collect(source) == before, "The target's pre-existing records remain byte-identical")
    await donor.close(); await target.close()
  }

  private func memory(_ root: URL, device: String) async throws -> (DeckMemoryStore, URL) {
    let data = root.appendingPathComponent("Data")
    let store = try await DeckMemoryStore.open(root: root.appendingPathComponent("Memory"), dataRoot: data, embedder: nil, watch: false)
    let state = data.appendingPathComponent("cloud/" + subject + "/memory")
    try await store.cloudResumeCapture(stateRoot: state)
    await store.cloudSetDevice(device)
    await store.cloudSetClock { 1_800_000_000_000 }
    return (store, state.appendingPathComponent("snapshots"))
  }
  private func write(_ root: URL, path: String, text: String) throws {
    let file = root.appendingPathComponent("Memory/" + path)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file)
  }

  @Test func defaultMemoryCapturesCurrentRetainedBinAndImportedWithoutEchoReauthoring() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let aRoot = root.appendingPathComponent("a"), bRoot = root.appendingPathComponent("b")
    let (a, snapshotsA) = try await memory(aRoot, device: device)
    let (b, snapshotsB) = try await memory(bRoot, device: otherDevice)
    let path = "hoot/notes/capture.md"
    try write(aRoot, path: path, text: "# First retained text\n")
    try await a.cloudCaptureChangedFiles(paths: [path])
    let sourceA = try BackendArrivalRecords.memory(store: a, deviceId: device, row: "I01", snapshotRoot: snapshotsA, keyEpoch: 1)
    let first = try await collect(sourceA)
    let originals = try operations(first)
    try await a.captureKeepForArrival(originals, path: path, binned: false)
    try write(aRoot, path: path, text: "# Current text\n")
    try await a.cloudCaptureChangedFiles(paths: [path])
    let current = try await collect(sourceA)
    try contains(current, originals: originals)
    let adapterB = try BackendCloudBrainMemory(store: b, deviceId: otherDevice, inventoryRow: "I01", snapshotRoot: snapshotsB)
    let prepared = try await adapterB.validateIncoming(operations(current), files: [])
    _ = try await adapterB.applyPrepared(prepared, origin: .init(deviceId: device, sequence: .init(1)))
    let imported = try await collect(BackendArrivalRecords.memory(store: b, deviceId: otherDevice, row: "I01", snapshotRoot: snapshotsB, keyEpoch: 1))
    try contains(imported, originals: operations(current))
    #expect(imported.contains { $0.originDeviceId == device })
    try await a.captureKeepForArrival(originals, path: path, binned: true)
    try FileManager.default.removeItem(at: aRoot.appendingPathComponent("Memory/" + path))
    try await a.cloudMarkMemoryAbsent(path, at: 1_800_000_000_000)
    try contains(try await collect(sourceA), originals: originals)
    await a.close(); await b.close()
  }

  @Test func handDeletedMemoryStaysHeldAndMarkedNotOnThisComputer() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let (store, snapshots) = try await memory(root, device: device)
    let path = "hoot/notes/hand-deleted.md"
    try write(root, path: path, text: "# Keep in the Cloud\n")
    try await store.cloudCaptureChangedFiles(paths: [path])
    let source = try BackendArrivalRecords.memory(store: store, deviceId: device, row: "I01", snapshotRoot: snapshots, keyEpoch: 1)
    let before = try await collect(source)
    try FileManager.default.removeItem(at: root.appendingPathComponent("Memory/" + path))
    try await store.cloudMarkMemoryAbsent(path, at: 1_800_000_000_000)
    try contains(try await collect(source), originals: operations(before))
    let mark = try await store.captureArrivalMark(path)
    #expect(BackendArrivalRecords.localDisposition(mark, syncEnabled: true) == .notOnThisDevice)
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Memory/" + path).path))
    await store.close()
  }

  @Test func memoryWithMissingRetainedBytesOrClosedStoreNeverReportsComplete() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let (store, snapshots) = try await memory(root, device: device)
    let path = "hoot/notes/missing-retained.md"
    try write(root, path: path, text: "# Retained\n")
    try await store.cloudCaptureChangedFiles(paths: [path])
    let source = try BackendArrivalRecords.memory(store: store, deviceId: device, row: "I01", snapshotRoot: snapshots, keyEpoch: 1)
    try await store.captureKeepForArrival(operations(try await collect(source)), path: path, binned: false)
    try await store.captureBreakKeptBytes(path)
    await #expect(throws: CloudFailure.unavailable) { _ = try await collect(source) }
    await store.close()
    await #expect(throws: (any Error).self) { _ = try await collect(source) }
  }

  @Test func missingOriginalMemoryPartIsNotRecreatedByTheLegacyExporter() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let (store, snapshots) = try await memory(root, device: device)
    let path = "hoot/notes/missing-original.md"
    try write(root, path: path, text: "# Original version\n")
    try await store.cloudCaptureChangedFiles(paths: [path])
    let source = try BackendArrivalRecords.memory(store: store, deviceId: device, row: "I01", snapshotRoot: snapshots, keyEpoch: 1)
    let originals = try operations(try await collect(source))
    try await store.captureKeepForArrival(originals, path: path, binned: false)
    try write(root, path: path, text: "# Current version\n")
    try await store.cloudCaptureChangedFiles(paths: [path])
    _ = try await collect(source)
    let original = try #require(originals.first { $0.source.recordId == "file/" + path })
    try await store.captureRemoveOriginalOperation(original.opId)
    await #expect(throws: CloudFailure.unavailable) { _ = try await collect(source) }
    #expect(try await store.captureOriginalOperationCount(original.opId) == 0)
    await store.close()
  }

  @Test func defaultSettingsUnknownStoreSchemaCannotClaimAnEmptyCompleteList() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let (owner, store, origins) = try settings(root)
    var handle: OpaquePointer?
    let opened = sqlite3_open_v2(store.file.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
    guard let handle else { throw CloudFailure.unavailable }
    defer { sqlite3_close(handle) }
    guard opened == SQLITE_OK else { throw CloudFailure.unavailable }
    guard sqlite3_exec(handle, "PRAGMA user_version=999", nil, nil, nil) == SQLITE_OK else { throw CloudFailure.unavailable }
    let source = try BackendArrivalRecords.settings(owner: owner, store: store, account: account(device), origins: origins, keyEpoch: 1)
    await #expect(throws: CloudFailure.unsupportedFormat) { _ = try await collect(source) }
  }

  @Test func deviceKindChoicePreventsMemoryCaptureAndKeepsTheKnownCloudList() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let (store, snapshots) = try await memory(root, device: device)
    let path = "hoot/notes/kind-choice.md"
    try write(root, path: path, text: "# Known Cloud content\n")
    try await store.cloudCaptureChangedFiles(paths: [path])
    let source = try BackendArrivalRecords.memory(store: store, deviceId: device, row: "I01", snapshotRoot: snapshots, keyEpoch: 1)
    let known = try await collect(source)
    // Reuse the owner's actual URL: reconstructing an existing directory changes its URL identity.
    guard let state = await store.cloudStateRoot else { throw CloudFailure.unavailable }
    try await store.cloudResumeCapture(stateRoot: state, rows: ["I02"])
    await #expect(throws: CloudFailure.unavailable) { _ = try await collect(source) }
    let retained = try CloudArrivalCompatibility.retainingCatalog(known: known, observed: [])
    #expect(Set(retained.map(\.versionId)) == Set(known.map(\.versionId)))
    #expect(BackendArrivalRecords.localDisposition(nil, syncEnabled: false) == .syncOff)
    await store.close()
  }

  @Test(arguments: ["project-folders", "rules", "cloud-folder", "artifacts"])
  func defaultDiskScanKeepsProjectOwnedLogsAndHistory(kind: String) throws {
    let folder = try scratch(); defer { try? FileManager.default.removeItem(at: folder) }
    for (path, text) in [("logs/build.log", "Project-owned log"), ("history/previous.md", "Project-owned history"), ("README.md", "Project document")] {
      let file = folder.appendingPathComponent(path)
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: file)
    }
    let root = try BackendArrivalProjects.Root(sourceId: "capture-" + kind, local: folder,
      path: .init(anchor: .project, projectId: "capture-project", rootId: device), kind: kind)
    let origin = device
    let ports = BackendArrivalProjects.Ports(ownership: { _, _ in .content }, protect: { candidate in
      .init(storageClass: .brain, content: candidate.node.type == .file ? .file(candidate.local) : .none)
    }, version: { id, hash, at in
      .init(id: try CloudConversationIdentity.uuid([id, hash]), parents: [], deviceId: origin, modifiedAt: at)
    }, portableLink: { _, _ in throw CloudFailure.unsupportedFormat })
    let result: BackendArrivalProjects.Result
    switch kind {
    case "rules": result = BackendArrivalProjects.rules(root: root, ports: ports, brainEpoch: 1, secretsEpoch: 1)
    case "cloud-folder": result = BackendArrivalProjects.cloudFolder(root: root, ports: ports, brainEpoch: 1, secretsEpoch: 1)
    case "artifacts": result = BackendArrivalProjects.artifacts(root: root, ports: ports, brainEpoch: 1, secretsEpoch: 1)
    default: result = BackendArrivalProjects.scan(root: root, ports: ports, brainEpoch: 1, secretsEpoch: 1)
    }
    #expect(result.complete)
    #expect(result.files.contains { $0.entry.path?.segments == ["logs", "build.log"] })
    #expect(result.files.contains { $0.entry.path?.segments == ["history", "previous.md"] })
    #expect(result.exclusions.isEmpty)
  }

  @Test func defaultFactoryRejectsAnAdapterThatOnlyHasALegacyOutbox() async throws {
    let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let owner = try BackendTaskConfiguration(persistence: .init(directory: root, ownership: .exclusive))
    try await owner.start()
    _ = try await owner.saveAgent(agent("held"))
    let legacy = BackendCloudBrainAgents.adapter(owner: owner, account: try account(device))
    let source = try BackendArrivalRecords.seats(adapter: legacy, keyEpoch: 1)
    await #expect(throws: CloudFailure.unavailable) { _ = try await collect(source) }
  }
}

fileprivate extension DeckMemoryStore {
  func captureKeepForArrival(_ operations: [CloudOperation], path: String, binned: Bool) throws {
    let keeper = try cloudKeeper()
    guard let op = operations.first(where: { $0.source.recordId == "file/" + path }) else { throw CloudFailure.unavailable }
    let part = try cloudValidatePart(op, row: "I01")
    guard part.count == 1, let bytes = Data(base64Encoded: part.data) else { throw CloudFailure.unavailable }
    let item = Self.oneRuleItemKey(path)
    if binned {
      _ = try keeper.binPut(kind: Self.oneRuleKind, itemKey: item, name: "Fixture note", place: nil, path: path,
        removedAt: 1_800_000_000_000, device: op.originDevice, content: bytes, shown: true, now: 1_800_000_000_000)
    } else {
      _ = try keeper.keep(kind: Self.oneRuleKind, itemKey: item, name: "Fixture note", place: nil,
        at: op.createdAt, device: op.originDevice, content: bytes, now: 1_800_000_000_000)
    }
    try keeper.setRevision(itemKey: item, sha256: part.resourceHash, storeId: part.storeId, resourceKey: part.key, revision: part.version)
  }
  func captureRemoveOriginalOperation(_ id: String) throws {
    try db.run("DELETE FROM cloud_memory_parts WHERE op_id=?", [.text(id)])
  }
  func captureOriginalOperationCount(_ id: String) throws -> Int64 {
    try db.first("SELECT COUNT(*) FROM cloud_memory_parts WHERE op_id=?", [.text(id)])?.int(0) ?? 0
  }
  func captureArrivalMark(_ path: String) throws -> CloudDeleteMark? { try CloudDeleteState(memory: db).mark(at: path) }
  func captureBreakKeptBytes(_ path: String) throws {
    let keeper = try cloudKeeper()
    guard let item = try keeper.versions(itemKey: Self.oneRuleItemKey(path)).first else { throw CloudFailure.unavailable }
    try FileManager.default.removeItem(at: keeper.contentURL(kind: item.kind, sha256: item.sha256))
  }
}
