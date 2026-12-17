import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("ArrivalInventoryTests")
struct ArrivalInventoryTests {
  private let device = "10000000-0000-4000-8000-000000000001"
  private let otherDevice = "10000000-0000-4000-8000-000000000002"
  private let rootId = "10000000-0000-4000-8000-000000000003"

  private func operation(_ id: String = "seat-1", revision: String = "10000000-0000-4000-8000-000000000004",
                         at: Int64 = 100, parents: [String] = [], text: String = "card", row: String = "I10") throws -> CloudOperation {
    let value = CloudValue(.object([.init("card", .string(text))]))
    let domain = row == "I21" ? "settings" : (row == "I12" ? "tasks" : (row == "I01" ? CloudBrainMemoryFormat.domain(row) : "agents"))
    let version = try CloudConversationIdentity.uuid([id, revision])
    return .init(v: 1, opId: version, originDevice: device, domain: domain,
      entityId: id, revision: version, parents: parents, kind: .put,
      source: .init(sourceId: "synthetic-store", recordId: id), createdAt: at, payload: value,
      payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(value)))
  }

  private func source(_ operations: [CloudOperation] = [], row: String = "I10") throws -> BackendArrivalRecords.Source {
    let adapter = InventoryAdapter(rows: [row], operations: operations)
    return try row == "I21" ? BackendArrivalRecords.settings(adapter: adapter, keyEpoch: 1)
      : BackendArrivalRecords.seats(adapter: adapter, keyEpoch: 1)
  }

  private func collect(_ source: BackendArrivalRecords.Source) async throws -> [ArrivalEntry] {
    var result: [ArrivalEntry] = []
    for try await page in await source.pages(cut: .init(snapshotId: device, at: 100, watermarks: [:])) {
      result += page.entries
    }
    return result
  }

  @Test func all22SeatsTravelAndNewerAppCardWins() async throws {
    let operations = try (0..<22).map { try operation("seat-" + String($0)) }
    let entries = try await collect(source(operations))
    #expect(entries.count == 22)
    #expect(Set(entries.map(\.recordId)).count == 22)
    let old = try source().entry(operation(text: "old imported card"))
    let new = try source().entry(operation(revision: otherDevice, at: 200, text: "new app card"))
    let resolved = try CloudArrivalCompatibility.resolve([new, old, old])
    #expect(resolved.current.versionId == new.versionId)
    #expect(resolved.current.payload.raw["value"]["card"].string == "new app card")
    #expect(resolved.retained == [old])
  }

  @Test func recordSnapshotKeepsIdsParentsAndOriginalFieldStamps() async throws {
    let op = try operation(parents: [otherDevice])
    let entries = try await collect(source([op]))
    let entry = try #require(entries.first)
    #expect(entry.recordId == op.entityId)
    #expect(entry.versionId == op.revision)
    #expect(entry.parents == op.parents)
    #expect(entry.modifiedAt == op.createdAt)
    #expect(entry.payload.raw["fields"]["card"]["value"].string == "card")
    #expect(entry.payload.raw["fields"]["card"]["changedAt"].number == 100)
    let decoded = try JSONDecoder().decode(CloudOperation.self,
      from: CloudWire.canonical(CloudValue(entry.payload.raw["legacyOperation"])))
    #expect(decoded == op)
  }

  @Test func settingsKeepNewerFieldAndReplacedVersion() throws {
    let a = "setting-a", b = "setting-b"
    let first = CloudBrainMergeVersion(table: 1, minTable: 1, baseline: false,
      fields: ["key": .string("theme"), "value": .string("dark")],
      stamps: ["key": .init(time: 10, op: a), "value": .init(time: 100, op: a)])
    let second = CloudBrainMergeVersion(table: 1, minTable: 1, baseline: false,
      fields: ["key": .string("theme"), "value": .string("light")],
      stamps: ["key": .init(time: 10, op: b), "value": .init(time: 200, op: b)])
    let graph = CloudBrainMergeGraph([
      .init(opId: a, parents: [], device: device, time: 100, baseline: false),
      .init(opId: b, parents: [], device: otherDevice, time: 200, baseline: false)
    ])
    let view = try CloudBrainMerge.view(graph.heads, payloads: [a: first, b: second], graph: graph, table: CloudBrainMergeTables.setting)
    #expect(view.fields["value"]?.string == "light")
    #expect(view.conflicts.contains { $0.field == "value" && $0.value.string == "dark" })
  }

  @Test func tasksRequireCompleteAttachmentAndHistoryLinks() throws {
    let adapter = InventoryAdapter(rows: ["I12"], operations: [])
    #expect(throws: CloudFailure.unavailable) {
      try BackendArrivalRecords.Source(kind: "tasks", adapter: adapter, keyEpoch: 1)
    }
    let source = try BackendArrivalRecords.tasks(adapter: adapter, keyEpoch: 1, links: { _ in
      .init(comments: CloudValue(.array([])), attachments: ["attachment-1"], runHistory: ["run-1"])
    }, place: { _, _ in true })
    let entry = try source.entry(operation(row: "I12"))
    #expect(entry.payload.raw["attachments"].elements?.first?.string == "attachment-1")
    #expect(entry.payload.raw["runHistory"].elements?.first?.string == "run-1")
    let shown = CloudBrainTasks.show(.object([.init("id", .string("local:1")), .init("process", .string("running"))]),
      existing: nil, operationID: device, localPath: { _, _ in nil })
    #expect(shown["stopped"].bool == true)
    #expect(shown["sessionId"].isNullish)
  }

  @Test func memoryAdapterIsPagedAndKeepsItsRowIdentity() async throws {
    let adapter = InventoryAdapter(rows: ["I01"], operations: [try operation("memory-row", row: "I01")])
    let source = try BackendArrivalRecords.memory(adapter: adapter, keyEpoch: 1)
    let entries = try await collect(source)
    #expect(entries.first?.kind == "memory")
    #expect(entries.first?.payload.raw["row"].string == "I01")
  }

  @Test func focusReadmeLocalSettingsBinarySkillsAndProjectLogsAreCovered() throws {
    let fixture = try VirtualInventory([
      "FOCUS.md": Data("focus".utf8), "README.md": Data("readme".utf8),
      ".claude/settings.local.json": Data("{\"model\":\"fixture\"}".utf8),
      ".agents/skills/draw/asset.png": Data([0, 255, 1, 128]), "notes/history.log": Data("project log".utf8),
      ".agents/skills/draw/dist/texture.bin": Data([2, 128])
    ], rootId: rootId)
    let result = BackendArrivalProjects.scan(root: fixture.root, ports: fixture.ports(), brainEpoch: 1, secretsEpoch: 2)
    #expect(result.complete)
    let files = result.files.filter { $0.observed.type == .file }
    #expect(files.count == 6)
    #expect(files.contains { $0.entry.path?.segments == ["FOCUS.md"] && $0.entry.kind == "project-folders" })
    #expect(files.contains { $0.entry.path?.segments == ["README.md"] })
    #expect(files.contains { $0.entry.path?.segments.last == "settings.local.json" && $0.entry.kind == "rules" })
    #expect(files.contains { $0.entry.path?.segments.last == "asset.png" && $0.entry.kind == "rules" })
    #expect(files.contains { $0.entry.path?.segments.last == "history.log" })
    #expect(files.contains { $0.entry.path?.segments.last == "texture.bin" })
  }

  @Test func buildCachesDependenciesAreMadeHereAndGitCodeIsDelegated() throws {
    let fixture = try VirtualInventory([
      "build/app": Data(), "node_modules/pkg/index.js": Data(), "DerivedData/cache": Data(),
      ".build/object": Data(), ".cache/temp": Data(), ".git/objects/a": Data(),
      "src/main.swift": Data(), "README.md": Data(), "package-lock.json": Data()
    ], rootId: rootId)
    let result = BackendArrivalProjects.scan(root: fixture.root, ports: fixture.ports(), brainEpoch: 1, secretsEpoch: 2)
    #expect(result.complete)
    #expect(result.exclusions.count == 5)
    #expect(result.delegated.count == 2)
    #expect(result.files.filter { $0.observed.type == .file }.count == 2)
    #expect(result.files.allSatisfy { !["code", "made-here"].contains($0.entry.kind) })
  }

  @Test func fileLargerThan25MBIsIncludedAndStreamedFromScratch() throws {
    // Foundation keeps macOS's /var temp alias even after resolving it; that is a symlink parent.
    // Use the same physical package scratch convention as the receiver's strict path tests.
    let scratch = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent(".arrival-inventory-scratch/" + UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let file = scratch.appendingPathComponent("large.bin")
    try Data([7]).write(to: file)
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: 26 * 1024 * 1024)
    try handle.close()
    let root = try BackendArrivalProjects.Root(sourceId: "scratch-large", local: scratch,
      path: .init(anchor: .project, projectId: "fixture-project", rootId: rootId))
    let ports = VirtualInventory.makePorts(disk: .local)
    let result = BackendArrivalProjects.scan(root: root, ports: ports, brainEpoch: 1, secretsEpoch: 2)
    #expect(result.complete)
    let captured = try #require(result.files.first)
    #expect(captured.entry.rawBytes.value == 26 * 1024 * 1024)
    if case .file(let local) = captured.content { #expect(local == file) }
    else { Issue.record("Large file was buffered instead of streamed") }
  }

  @Test func cloudFolderAndArtifactsUseSameUncappedInventory() throws {
    for kind in ["cloud-folder", "artifacts"] {
      let fixture = try VirtualInventory(["image.bin": Data([255, 0])], rootId: rootId, kind: kind)
      let result = kind == "cloud-folder"
        ? BackendArrivalProjects.cloudFolder(root: fixture.root, ports: fixture.ports(), brainEpoch: 1, secretsEpoch: 2)
        : BackendArrivalProjects.artifacts(root: fixture.root, ports: fixture.ports(), brainEpoch: 1, secretsEpoch: 2)
      #expect(result.complete)
      #expect(result.files.first?.entry.kind == kind)
      #expect(try result.inventory(kind: kind).bytes.value == 2)
    }
  }

  @Test func localJSONSecretsAreSplitAndLooseKeysNeverEnterBrain() throws {
    let json = Data("{\"model\":\"fixture\",\"env\":{\"API_KEY\":\"synthetic-value\"}}".utf8)
    let fixture = try VirtualInventory([".claude/settings.local.json": json, "credentials/test.pem": Data([1, 2])], rootId: rootId)
    let ports = fixture.ports(protect: { candidate in
      if candidate.local.lastPathComponent == "settings.local.json" {
        return try BackendArrivalProjects.splitJSON(json, recordId: candidate.recordId, isSecret: { $0 == "API_KEY" })
      }
      return .init(storageClass: .secrets, content: .file(candidate.local))
    })
    let result = BackendArrivalProjects.scan(root: fixture.root, ports: ports, brainEpoch: 1, secretsEpoch: 2)
    #expect(result.complete)
    let settings = try #require(result.files.first { $0.entry.kind == "rules" && $0.observed.type == .file })
    if case .bytes(let data) = settings.content {
      #expect(!String(decoding: data, as: UTF8.self).contains("synthetic-value"))
      #expect(String(decoding: data, as: UTF8.self).contains("secretRef"))
    } else { Issue.record("Expected split settings bytes") }
    let keys = result.files.filter { $0.entry.kind == "keys" && $0.observed.type == .file }
    #expect(keys.count == 2)
    #expect(keys.allSatisfy { $0.entry.storageClass == .secrets && $0.entry.keyEpoch == 2 })
  }

  @Test func knownSecretClassificationCannotBeDowngradedToBrain() throws {
    let fixture = try VirtualInventory(["private_keys/key.pem": Data([1])], rootId: rootId)
    let result = BackendArrivalProjects.scan(root: fixture.root, ports: fixture.ports(protect: { candidate in
      .init(storageClass: .brain, content: .file(candidate.local))
    }), brainEpoch: 1, secretsEpoch: 2)
    #expect(!result.complete)
    #expect(!result.files.contains { $0.observed.type == .file })
    #expect(throws: CloudFailure.unavailable) { try result.inventory(kind: "keys") }
  }

  @Test func concurrentOldAndNewEditsAreRetainedAndReplayNeverFlipsThem() throws {
    let old = try source().entry(operation(text: "old"))
    let new = try source().entry(operation(revision: otherDevice, at: 200, text: "new"))
    for versions in [[old, new], [new, old], [new, old, new, old]] {
      let result = try CloudArrivalCompatibility.resolve(versions)
      #expect(result.current == new)
      #expect(result.retained == [old])
    }
  }

  @Test func descendantWinsBeforeClockAndTransitiveParentsAreHonoured() throws {
    let first = try source().entry(operation(at: 900))
    let middle = try source().entry(operation(revision: otherDevice, at: 500, parents: [first.versionId]))
    let last = try source().entry(operation(revision: rootId, at: 100, parents: [middle.versionId]))
    let result = try CloudArrivalCompatibility.resolve([first, last, middle])
    #expect(result.current == last)
    #expect(result.retained.count == 2)
  }

  @Test func deterministicTieBreakAndRevisionEquivocationRefusal() throws {
    let a = try source().entry(operation())
    let b = try source().entry(operation(revision: otherDevice))
    #expect(try CloudArrivalCompatibility.resolve([a, b]).current == CloudArrivalCompatibility.resolve([b, a]).current)
    let forged = try source().entry(operation(text: "different bytes under same revision"))
    #expect(throws: CloudFailure.idReused) { try CloudArrivalCompatibility.resolve([a, forged]) }
  }

  @Test func failedScanAndMissingRootNeverDeleteKnownCloudEntries() throws {
    let known = try source().entry(operation())
    let fixture = try VirtualInventory(["README.md": Data()], rootId: rootId)
    let broken = BackendArrivalProjects.Disk(node: { _ in throw CloudFailure.unavailable },
      children: { _ in throw CloudFailure.unavailable }, hash: { _ in throw CloudFailure.unavailable },
      link: { _ in throw CloudFailure.unavailable })
    let result = BackendArrivalProjects.scan(root: fixture.root, ports: VirtualInventory.makePorts(disk: broken), brainEpoch: 1, secretsEpoch: 2)
    #expect(!result.complete)
    #expect(try CloudArrivalCompatibility.retainingCatalog(known: [known], observed: result.files.map(\.entry)) == [known])
    #expect(throws: CloudFailure.unavailable) { try result.inventory(kind: "project-folders") }
  }

  @Test func shorterSuccessfulScanAlsoKeepsKnownCatalogAndUnknownKinds() throws {
    let original = try source().entry(operation())
    let raw = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(original)).raw
      .setting("kind", .string("future-kind"))
    let known = try JSONDecoder().decode(ArrivalEntry.self, from: CloudWire.canonical(CloudValue(raw)))
    let fixture = try VirtualInventory([:], rootId: rootId)
    let result = BackendArrivalProjects.scan(root: fixture.root, ports: fixture.ports(), brainEpoch: 1, secretsEpoch: 2)
    #expect(result.complete)
    #expect(try result.inventory(kind: "project-folders").count == .zero)
    #expect(try CloudArrivalCompatibility.retainingCatalog(known: [known], observed: []) == [known])
  }

  @Test func unreadableChildAndReplacedRootCannotClaimCompleteness() throws {
    let fixture = try VirtualInventory(["README.md": Data()], rootId: rootId)
    let disk = fixture.disk
    let state = InventoryCounter()
    let replaced = BackendArrivalProjects.Disk(node: { url in
      if url == fixture.root.local && state.next() > 1 { throw CloudFailure.versionChanged }
      return try disk.node(url)
    }, children: disk.children, hash: { _ in throw CloudFailure.unavailable }, link: disk.link)
    let result = BackendArrivalProjects.scan(root: fixture.root, ports: VirtualInventory.makePorts(disk: replaced), brainEpoch: 1, secretsEpoch: 2)
    #expect(!result.complete)
    #expect(!result.failures.isEmpty)
  }

  @Test func inventoryRootsAreOrderIndependentAndIncludeZeroSources() throws {
    let entries = try [source().entry(operation("one")), source().entry(operation("two", revision: otherDevice))]
    let inventory = try CloudArrivalCompatibility.inventory(entries)
    #expect(try inventory == CloudArrivalCompatibility.inventory(Array(entries.reversed())))
    #expect(inventory.count.value == 2)
    let zero = try CloudArrivalCompatibility.inventory([])
    #expect(zero.count == .zero)
    #expect(zero.bytes == .zero)
    let a = CloudArrivalCompatibility.Leaf(id: "a", inventory: inventory)
    let b = CloudArrivalCompatibility.Leaf(id: "b", inventory: zero)
    #expect(try CloudArrivalCompatibility.parentRoot([a, b]) == CloudArrivalCompatibility.parentRoot([b, a]))
    #expect(try CloudArrivalCompatibility.parentRoot([a]) != CloudArrivalCompatibility.parentRoot([a, b]))
  }

  @Test func legacyImportIsAtomicOnceWithSameVersionAndParents() async throws {
    let store = InventoryCompatibilityStore()
    let compatibility = CloudArrivalCompatibility(port: store.port)
    let op = try operation(parents: [otherDevice])
    let entry = try source().entry(op)
    #expect(try await compatibility.ingestLegacy(op, entry: entry))
    #expect(try await compatibility.ingestLegacy(op, entry: entry) == false)
    #expect(await store.savedEntries() == [entry])
    let failing = InventoryCompatibilityStore(fail: true)
    await #expect(throws: CloudFailure.unavailable) {
      try await CloudArrivalCompatibility(port: failing.port).ingestLegacy(op, entry: entry)
    }
    #expect(await failing.savedEntries().isEmpty)
  }

  @Test func unknownFormatsRetainExactSealedBytesAndSourceRoot() async throws {
    let store = InventoryCompatibilityStore()
    let compatibility = CloudArrivalCompatibility(port: store.port)
    let opaque = CloudArrivalCompatibility.Opaque(sourceId: "future-source", sourceRoot: String(repeating: "a", count: 64),
      format: "future-3", sealed: Data([0, 255, 8, 128]))
    try await compatibility.retainUnknown(opaque)
    #expect(await store.savedOpaque() == [opaque])
  }

  @Test func localAbsenceSurvivesNewerArrivalsAndExplicitDeleteGroupTravelsUnchanged() async throws {
    let intent = CloudDeleteIntent(place: "fixture-item", scope: .everywhere, by: .ai, mac: device,
      session: "fixture-session", agent: "fixture-agent", at: 100, group: otherDevice)
    let value = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(intent))
    let store = InventoryCompatibilityStore(deletes: [value])
    let compatibility = CloudArrivalCompatibility(port: store.port)
    try await compatibility.markNotOnDevice(recordId: "seat-1", deviceId: device)
    let op = try operation(revision: otherDevice, at: 300)
    try await compatibility.ingestLegacy(op, entry: source().entry(op))
    #expect(try await compatibility.mayPlace(recordId: "seat-1", deviceId: device) == false)
    #expect(try await compatibility.mayPlace(recordId: "seat-1", deviceId: otherDevice))
    #expect(try await compatibility.pendingDeleteIntents() == [value])
  }

  @Test func projectedPathSpellingReusesPublishedVersionWithoutUploadingOrFlipping() throws {
    let normalized = CloudSyncBytes.hash(Data("portable-hook".utf8))
    let fixture = try VirtualInventory([".codex/hooks.json": Data("source-path".utf8)], rootId: rootId)
    let first = BackendArrivalProjects.scan(root: fixture.root, ports: fixture.ports(protect: { _ in
      .init(storageClass: .brain, content: .bytes(Data("source-path".utf8)), normalizedSha256: normalized)
    }), brainEpoch: 1, secretsEpoch: 2)
    #expect(first.complete)
    let published = Dictionary(uniqueKeysWithValues: first.files.map { ($0.entry.recordId, $0.entry) })
    let base = fixture.ports(protect: { _ in
      .init(storageClass: .brain, content: .bytes(Data("this-device-path".utf8)), normalizedSha256: normalized)
    })
    let projected = BackendArrivalProjects.Ports(disk: base.disk, ownership: base.ownership, protect: base.protect,
      version: { id, _, _ in
        guard let entry = published[id] else { throw CloudFailure.unavailable }
        return .init(id: entry.versionId, parents: entry.parents, deviceId: entry.originDeviceId,
          modifiedAt: entry.modifiedAt, published: entry)
      }, portableLink: base.portableLink)
    let second = BackendArrivalProjects.scan(root: fixture.root, ports: projected, brainEpoch: 1, secretsEpoch: 2)
    #expect(second.complete)
    #expect(second.files.map(\.entry) == first.files.map(\.entry))
    #expect(second.files.allSatisfy { !$0.needsUpload })
  }

  @Test func samePortableIdentitySurvivesDifferentAbsoluteMacRoots() throws {
    let a = try VirtualInventory(["README.md": Data("fixture".utf8)], rootId: rootId,
      local: URL(fileURLWithPath: "/fixture/old-account/project"))
    let b = try VirtualInventory(["README.md": Data("fixture".utf8)], rootId: rootId,
      local: URL(fileURLWithPath: "/fixture/new-account/project"))
    let first = BackendArrivalProjects.scan(root: a.root, ports: a.ports(), brainEpoch: 1, secretsEpoch: 2)
    let second = BackendArrivalProjects.scan(root: b.root, ports: b.ports(), brainEpoch: 1, secretsEpoch: 2)
    #expect(first.complete && second.complete)
    #expect(first.files.map(\.entry) == second.files.map(\.entry))
  }

  @Test func changedContentCannotBePackedUsingOldScanHash() throws {
    let fixture = try VirtualInventory(["README.md": Data("before".utf8)], rootId: rootId)
    let result = BackendArrivalProjects.scan(root: fixture.root, ports: fixture.ports(), brainEpoch: 1, secretsEpoch: 2)
    let file = try #require(result.files.first)
    let disk = fixture.disk
    let changed = BackendArrivalProjects.Disk(node: disk.node, children: disk.children,
      hash: { _ in CloudSyncBytes.hash(Data("after".utf8)) }, link: disk.link)
    #expect(throws: CloudFailure.checksumMismatch) { try BackendArrivalProjects.verify(file, disk: changed) }
  }

  @Test func missingCoveragePageCannotTurnAnUnfinishedRecordScanIntoHere() async throws {
    let source = try BackendArrivalRecords.seats(adapter: InventoryAdapter(rows: ["I10"], operations: [], omitCoverage: true), keyEpoch: 1)
    await #expect(throws: CloudFailure.unavailable) { _ = try await collect(source) }
  }

  @Test func emptyProtectionCannotSilentlyDropAnOrdinaryFile() throws {
    let fixture = try VirtualInventory(["README.md": Data("content".utf8)], rootId: rootId)
    let result = BackendArrivalProjects.scan(root: fixture.root, ports: fixture.ports(protect: { _ in
      .init(storageClass: .brain, content: .none)
    }), brainEpoch: 1, secretsEpoch: 2)
    #expect(!result.complete)
    #expect(result.files.isEmpty)
  }

  @Test func truncated16SeatLegacyOutboxCannotClaim22AndFullCaptureCanSupplyThem() async throws {
    let all = try (0..<22).map { try operation("seat-" + String($0)) }
    let partial = InventoryAdapter(rows: ["I10"], operations: Array(all.prefix(16)), declaredItems: 22)
    let incomplete = try BackendArrivalRecords.seats(adapter: partial, keyEpoch: 1)
    await #expect(throws: CloudFailure.unavailable) { _ = try await collect(incomplete) }
    let full = InventoryAdapter(rows: ["I10"], operations: all)
    let capture = BackendArrivalRecords.Capture(inventory: { try await full.sourceInventory() },
      pages: { await full.snapshotPages(cut: $0) })
    let complete = try BackendArrivalRecords.seats(adapter: partial, keyEpoch: 1, capture: capture)
    #expect(try await collect(complete).count == 22)
  }
}

private actor InventoryAdapter: BackendArrivalRecordCapturing {
  nonisolated var arrivalRecordCapture: BackendArrivalRecords.Capture {
    .init(inventory: { try await self.sourceInventory() }, pages: { await self.snapshotPages(cut: $0) })
  }
  nonisolated let inventoryRows: [String]
  let operations: [CloudOperation]
  let omitCoverage: Bool
  let declaredItems: Int?
  init(rows: [String], operations: [CloudOperation], omitCoverage: Bool = false, declaredItems: Int? = nil) {
    inventoryRows = rows
    self.operations = operations
    self.omitCoverage = omitCoverage
    self.declaredItems = declaredItems
  }
  func sourceInventory() async throws -> [CloudSourceInventory] {
    [.init(sourceId: "synthetic-store", inventoryRow: inventoryRows[0], domain: "agents", items: declaredItems ?? operations.count,
      bytes: 0, complete: true, blockedReasons: [])]
  }
  func snapshot(cut: CloudSnapshotCut) async throws -> CloudDomainSnapshot {
    .init(cut: cut, operations: operations, files: [], coverage: omitCoverage ? [] : [.init(sourceId: "synthetic-store", inventoryRow: inventoryRows[0],
      complete: true, items: declaredItems ?? operations.count, bytes: 0, blockedReasons: [])])
  }
  func changes(after: String?) async -> AsyncThrowingStream<CloudOperation, Error> { AsyncThrowingStream { $0.finish() } }
  func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudPreparedImport { throw CloudFailure.unavailable }
  func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt { throw CloudFailure.unavailable }
  func verify(_ receipt: CloudImportReceipt) async throws -> CloudVerification { throw CloudFailure.unavailable }
}

private struct VirtualInventory: Sendable {
  let root: BackendArrivalProjects.Root
  let disk: BackendArrivalProjects.Disk
  init(_ files: [String: Data], rootId: String, kind: String = "project-folders",
       local: URL = URL(fileURLWithPath: "/fixture/arrival")) throws {
    root = try .init(sourceId: "fixture-files", local: local,
      path: .init(anchor: .project, projectId: "fixture-project", rootId: rootId), kind: kind)
    var directories = Set([local.path])
    for name in files.keys {
      var parent = local.appendingPathComponent(name).deletingLastPathComponent()
      while parent.path.hasPrefix(local.path) {
        directories.insert(parent.path)
        if parent == local { break }
        parent.deleteLastPathComponent()
      }
    }
    let folders = directories
    let bytes = Dictionary(uniqueKeysWithValues: files.map { (local.appendingPathComponent($0.key).path, $0.value) })
    disk = .init(node: { url in
      if folders.contains(url.path) { return .init(type: .directory, identity: url.path, bytes: 0, modifiedAt: 100, mode: 493) }
      guard let data = bytes[url.path] else { throw CloudFailure.unavailable }
      return .init(type: .file, identity: url.path, bytes: Int64(data.count), modifiedAt: 100, mode: 420)
    }, children: { url in
      Array(Set((Array(folders) + Array(bytes.keys)).compactMap { path -> String? in
        let child = URL(fileURLWithPath: path)
        return child != url && child.deletingLastPathComponent() == url ? child.lastPathComponent : nil
      }))
    }, hash: { url in
      guard let data = bytes[url.path] else { throw CloudFailure.unavailable }
      return CloudSyncBytes.hash(data)
    }, link: { _ in throw CloudFailure.unavailable })
  }
  func ports(protect: (@Sendable (BackendArrivalProjects.Candidate) throws -> BackendArrivalProjects.Protected)? = nil) -> BackendArrivalProjects.Ports {
    Self.makePorts(disk: disk, protect: protect)
  }
  static func makePorts(disk: BackendArrivalProjects.Disk,
                        protect: (@Sendable (BackendArrivalProjects.Candidate) throws -> BackendArrivalProjects.Protected)? = nil) -> BackendArrivalProjects.Ports {
    .init(disk: disk, ownership: { path, _ in
      [".git", "src"].contains(path.segments.first ?? "") ? .code : .content
    }, protect: protect ?? { candidate in
      .init(storageClass: BackendArrivalProjects.knownSecret(candidate.path.segments) ? .secrets : .brain,
        content: .file(candidate.local))
    }, version: { id, fingerprint, at in
      .init(id: try CloudConversationIdentity.uuid([id, fingerprint]), parents: [],
        deviceId: "10000000-0000-4000-8000-000000000001", modifiedAt: at)
    }, portableLink: { _, _ in throw ArrivalPathFailure.unsafeParent })
  }
}

private actor InventoryCompatibilityStore {
  var entries: [(CloudArrivalCompatibility.LegacyIdentity, ArrivalEntry)] = []
  var opaque: [CloudArrivalCompatibility.Opaque] = []
  var absent = Set<String>()
  let fail: Bool
  let deletes: [CloudValue]
  init(fail: Bool = false, deletes: [CloudValue] = []) {
    self.fail = fail
    self.deletes = deletes
  }
  nonisolated var port: CloudArrivalCompatibility.Port {
    .init(commitLegacy: { try await self.commit($0, $1) }, retainOpaque: { await self.keep($0) },
      localAbsence: { await self.mark($0, $1) }, placementAllowed: { await self.allowed($0, $1) },
      pendingDeletes: { await self.pending() })
  }
  func commit(_ identity: CloudArrivalCompatibility.LegacyIdentity, _ entry: ArrivalEntry) throws -> Bool {
    if fail { throw CloudFailure.unavailable }
    if let old = entries.first(where: { $0.0 == identity }) {
      guard old.1 == entry else { throw CloudFailure.idReused }
      return false
    }
    entries.append((identity, entry))
    return true
  }
  func keep(_ value: CloudArrivalCompatibility.Opaque) { opaque.append(value) }
  func mark(_ record: String, _ device: String) { absent.insert(record + ":" + device) }
  func allowed(_ record: String, _ device: String) -> Bool { !absent.contains(record + ":" + device) }
  func pending() -> [CloudValue] { deletes }
  func savedEntries() -> [ArrivalEntry] { entries.map { $0.1 } }
  func savedOpaque() -> [CloudArrivalCompatibility.Opaque] { opaque }
}

private final class InventoryCounter: @unchecked Sendable {
  let lock = NSLock()
  var value = 0
  func next() -> Int {
    lock.withLock {
      value += 1
      return value
    }
  }
}

extension ArrivalInventoryTests {
  @Test func joinedInventoryAndReceiverUseIdenticalLeafAndParentRoots() throws {
    let entries = try [source().entry(operation("first")), source().entry(operation("second"))]
    let capture = try CloudArrivalCompatibility.inventory(entries)
    let receive = try ArrivalWholeSetProof.records(entries)
    #expect(capture.count.value == receive.count)
    #expect(capture.bytes.value == receive.bytes)
    #expect(capture.root == receive.root)
    #expect(try CloudArrivalCompatibility.parentRoot([.init(id: "seats", inventory: capture)]) ==
      ArrivalWholeSetProof.branches([.init(id: "seats", summary: receive)]).root)
  }

  @Test func joinedProjectLogsAndHistoryAreContent() throws {
    let fixture = try VirtualInventory(["logs/customer.log": Data("history".utf8), "history.log": Data("work".utf8)], rootId: rootId)
    let result = BackendArrivalProjects.scan(root: fixture.root, ports: fixture.ports(), brainEpoch: 1, secretsEpoch: 2)
    #expect(result.complete)
    #expect(result.files.filter { $0.observed.type == .file }.count == 2)
    #expect(result.exclusions.isEmpty)
  }

  @Test func joinedLocalMarksPreventCaptureAndKeepKnownCatalog() throws {
    let fixture = try VirtualInventory(["README.md": Data("known".utf8)], rootId: rootId)
    let base = fixture.ports()
    let original = BackendArrivalProjects.scan(root: fixture.root, ports: base, brainEpoch: 1, secretsEpoch: 2)
    let ports = BackendArrivalProjects.Ports(disk: base.disk, ownership: base.ownership,
      protect: { _ in throw CloudFailure.invalidRequest }, version: base.version, portableLink: base.portableLink,
      disposition: { _ in .notOnThisDevice })
    let marked = BackendArrivalProjects.scan(root: fixture.root, ports: ports, brainEpoch: 1, secretsEpoch: 2)
    #expect(marked.complete)
    #expect(marked.files.isEmpty)
    #expect(try CloudArrivalCompatibility.retainingCatalog(known: original.files.map(\.entry), observed: marked.files.map(\.entry)) == original.files.map(\.entry))
    #expect(BackendArrivalRecords.localDisposition(.init(place: "README.md", mark: .notOnThisMac, at: 1), syncEnabled: true) == .notOnThisDevice)
    #expect(BackendArrivalRecords.localDisposition(nil, syncEnabled: false) == .syncOff)
    #expect(BackendArrivalRecords.localDisposition(nil, syncEnabled: true) == .required)
  }

  @Test func joinedDeleteConversionsPreserveReleasedScopeActorGroupAndSealedPlace() throws {
    let intent = CloudDeleteIntent(place: "private/project/file", scope: .cloud, by: .ai, mac: device,
      session: "session", agent: "seat", at: 10, group: otherDevice)
    let catalog = try BackendArrivalRecords.catalogDeleteIntent(intent, removals: [.init(kind: "memory", projectId: nil, items: try .init(1))])
    #expect(catalog.scope == "cloud" && catalog.by == "ai" && catalog.mac == device)
    #expect(catalog.session == "session" && catalog.agent == "seat" && catalog.group == otherDevice)
    #expect(!String(decoding: try CloudArrivalWire.encode(catalog), as: UTF8.self).contains(intent.place))
    let sealed = try BackendArrivalRecords.sealedRemoval(intent, kind: "memory")
    #expect(sealed.place?.raw.string == intent.place)
    #expect(sealed.by == "ai" && sealed.group == otherDevice)
    #expect(throws: ArrivalFailure.invalidWire) { _ = try BackendArrivalRecords.sealedRemoval(intent, kind: "tasks") }
  }
}
