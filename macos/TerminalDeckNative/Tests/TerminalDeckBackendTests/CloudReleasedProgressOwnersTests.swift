import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("Released progress — two isolated Macs, real owners and sign-in", .serialized, .timeLimit(.minutes(1)))
struct CloudReleasedProgressOwnersTests {
  /// The domains and source ids the released owners give the engine (BackendCloudCodeBackup, BackendCloudFolder,
  /// the saved-password stores, BackendCloudPrograms, BackendCloudReleasedChats, the background folders).
  static let kindDomains: [(domain: String, sources: [String])] = [
    ("backup", ["code-backup"]), (CloudBrainFilesFormat.domain("I26"), ["files/I26/projects"]),
    ("api-key", ["api"]), ("ssh", ["ssh"]), ("app", ["signing", "ai-settings", "provider-logins"]),
    ("browser-password", ["browser-passwords"]), ("browser-cookies", ["browser-data"]),
    ("ai-programs", ["required-programs"]), ("conversations-claude", ["claude"]),
    (CloudBrainFilesFormat.domain("I20"), ["session-chats"]),
    (CloudBrainFilesFormat.domain("I28"), ["files/I28/routines"]), (CloudBrainFilesFormat.domain("I29"), ["files/I29/devprocesses"])]

  private func engine(_ root: URL, device: String, service: CloudUpgradeFixtureService) throws -> CloudSyncEngine {
    let subject = CloudSubject(issuer: "https://issuer.example.invalid/auth/v1", sub: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
    let store = try CloudSyncStore(root: root, subject: subject)
    let content = try CloudSyncContent(subject: subject.sub, epoch: 1, keyProvider: { _ in Data(repeating: 19, count: 32) })
    return try CloudSyncEngine(store: store, transport: service, objects: service, content: content,
      budget: CloudSyncBudget(store: store), subject: subject.sub, deviceId: device, epoch: 1,
      brainDomains: Set([CloudBrainMemoryFormat.domain("I01")] + Self.kindDomains.map(\.domain)),
      signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) },
      verifySignature: { _, _ in })
  }

  @Test func cleanMacSignsInAndProgressFollowsReleasedDiskPlacementWithoutV2() async throws {
    let a = try CloudBrainMemoryFixture(), b = try CloudBrainMemoryFixture()
    let f = try CloudAccountFixture.make()
    try a.write("hoot/notes/progress.md", "---\nid: progress-note\ndate: 1970-01-01T00:16:40Z\nseat: hoot\ntype: note\n---\n# From Mac A\nActual bytes from the released sync path.\n")
    _ = try await a.store.reindex()
    let operations = try await a.snapshot("I01").operations
    #expect(!operations.isEmpty)
    let service = CloudUpgradeFixtureService(device: a.deviceId)
    let sender = try engine(a.base.appendingPathComponent("sync"), device: a.deviceId, service: service)
    _ = try await sender.enqueue(operations)
    _ = try await sender.flush()
    // Source Mac is no longer involved. B starts with a clean disk and signs in.
    await sender.stop()
    await a.close()
    try await b.activate("I01")
    await service.switchDevice(b.deviceId)
    let reader = try engine(b.base.appendingPathComponent("sync"), device: b.deviceId, service: service)
    try await reader.register(adapter: b.adapter("I01"))
    await reader.bindPlacementProgress(owner: "memory", read: { [store = b.store] in
      [try await BackendCloudReleasedMeasurements.memory(store)]
    })
    let factory = BackendCloudAccountOutboxFactory { reader }
    let account = BackendCloudAccount(configuration: f.identity.configuration, identity: f.identity, http: f.server,
      transport: f.transport, outbox: factory, clock: { f.clock.now() }, monotonic: { f.clock.monotonic() })
    let head = await service.head
    await f.transport.setHead(CloudSequence(head))
    let callback = CloudHandoffCallback(port: 49555, pathToken: String(repeating: "a", count: 32))
    let url = try await account.beginSignIn(callback: callback, provider: "google")
    try await f.server.authorize(url)
    let state = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "state" }!.value!
    try await account.finishSignIn(code: "fixture-code", state: state, callback: callback)
    #expect(await account.state().phase == .signedIn)
    let before = await account.state()
    // The owner read itself: an error here names its cause instead of an empty status.
    let direct = try await BackendCloudReleasedMeasurements.memory(b.store)
    let beforeRows = try #require(before.placement, "the signed-in status carries the released measurements")
    let beforeMemory = try #require(beforeRows.first(where: { $0.kind == .memory }), "memory measured at sign-in: \(beforeRows)")
    let beforeHere = beforeMemory.counts.arrivedItems.value
    #expect(beforeHere == direct.counts.arrivedItems.value)
    #expect(try await b.store.cloudPageRead(withTitles: false, includeBin: false).here[.notes] == 0)
    #expect(!FileManager.default.fileExists(atPath: b.root.appendingPathComponent("hoot/notes/progress.md").path))
    _ = try await reader.pull()
    #expect(await account.refreshLocalProgress())
    let after = await account.state()
    let body = try String(contentsOf: b.root.appendingPathComponent("hoot/notes/progress.md"), encoding: .utf8)
    #expect(body.contains("Actual bytes from the released sync path."))
    let measured = try #require(after.placement?.first { $0.kind == .memory })
    #expect(measured.counts.arrivedItems.value > beforeHere)
    #expect(after.catchingUp == false)
    let rows = CloudReleasedProgress.rows(after.placement ?? [], caughtUp: after.catchingUp == false)
    #expect(rows.first?.text.contains("here") == true)
    #expect(rows.first { $0.kind == .code }?.measurement == nil)
    #expect(rows.first { $0.kind == .code }?.state == .coming)
    await reader.bindPlacementProgress(owner: "memory", read: nil)
    #expect(await account.refreshLocalProgress())
    #expect(await account.state().placement == [])
    try await account.signOut()
    await reader.stop()
    await b.close()
  }

  /// Mac A has code, project folders, keys, signing, saved passwords, browser data, AI settings, sign-ins and programs,
  /// both kinds of chats and a routine; nothing in SSH. Clean Mac B signs in, and after placement every row says its
  /// number from the owner's own count (SSH: "Nothing to bring") and the status line clears.
  @Test func everyKindCountsOnACleanMacAndTheStatusLineClearsOncePlaced() async throws {
    let a = try CloudBrainMemoryFixture(), b = try CloudBrainMemoryFixture()
    let f = try CloudAccountFixture.make()
    try a.write("hoot/notes/progress.md", "---\nid: progress-note\ndate: 1970-01-01T00:16:40Z\nseat: hoot\ntype: note\n---\n# From Mac A\nEvery kind.\n")
    _ = try await a.store.reindex()
    let service = CloudUpgradeFixtureService(device: a.deviceId)
    let sender = try engine(a.base.appendingPathComponent("sync"), device: a.deviceId, service: service)
    let counts: [String: Int] = ["code-backup": 2, "files/I26/projects": 3, "api": 2, "signing": 1, "ai-settings": 1,
      "provider-logins": 1, "browser-passwords": 2, "browser-data": 4, "required-programs": 2, "claude": 2,
      "session-chats": 2, "files/I28/routines": 1]
    var operations = try await a.snapshot("I01").operations
    for (domain, sources) in Self.kindDomains {
      for source in sources { for n in 0..<(counts[source] ?? 0) { operations.append(try Self.record(domain, source, n, device: a.deviceId)) } }
    }
    _ = try await sender.enqueue(operations)
    _ = try await sender.flush()
    await sender.stop()
    await a.close()
    try await b.activate("I01")
    await service.switchDevice(b.deviceId)
    let reader = try engine(b.base.appendingPathComponent("sync"), device: b.deviceId, service: service)
    try await reader.register(adapter: b.adapter("I01"))
    for (domain, sources) in Self.kindDomains {
      try await reader.register(adapter: KindAdapter(domain: domain, sources: sources, perProject: domain == "backup"))
    }
    await reader.bindPlacementProgress(owner: "memory", read: { [store = b.store] in
      [try await BackendCloudReleasedMeasurements.memory(store)]
    })
    // Agents, instruction files and tasks have their own owners and tests (the three other tests of this class and
    // their lanes'); here they say what those owners say on a Mac where everything of theirs is placed.
    await reader.bindPlacementProgress(owner: "others", read: {
      [try .init(kind: .seats, here: 1, complete: true), try .init(kind: .rules, here: 1, complete: true),
       try .init(kind: .tasks, here: 1, complete: true)]
    })
    let factory = BackendCloudAccountOutboxFactory { reader }
    let account = BackendCloudAccount(configuration: f.identity.configuration, identity: f.identity, http: f.server,
      transport: f.transport, outbox: factory, clock: { f.clock.now() }, monotonic: { f.clock.monotonic() })
    await f.transport.setHead(CloudSequence(await service.head))
    let callback = CloudHandoffCallback(port: 49556, pathToken: String(repeating: "b", count: 32))
    let url = try await account.beginSignIn(callback: callback, provider: "google")
    try await f.server.authorize(url)
    let state = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "state" }!.value!
    try await account.finishSignIn(code: "fixture-code", state: state, callback: callback)
    let before = CloudReleasedProgress.rows(await account.state().placement ?? [], caughtUp: false)
    #expect(before.first { $0.kind == .code }?.text.contains("still coming") == true, "\(before.map(\.text))")
    _ = try await reader.pull()
    #expect(await account.refreshLocalProgress())
    let after = await account.state()
    let rows = CloudReleasedProgress.rows(after.placement ?? [], caughtUp: after.catchingUp == false)
    let text = Dictionary(uniqueKeysWithValues: rows.map { ($0.kind, $0.text) })
    #expect(text[.code] == "2 here")
    #expect(text[.projectFolders] == "3 here")
    #expect(text[.keys] == "2 here")
    #expect(text[.ssh] == "Nothing to bring")
    #expect(text[.signing] == "1 here")
    #expect(text[.passwords] == "2 here")
    #expect(text[.browser] == "4 here")
    #expect(text[.aiSettings] == "1 here")
    #expect(text[.aiPrograms] == "2 here")
    #expect(text[.aiSignIns] == "1 here")
    #expect(text[.providerChats] == "2 here")
    #expect(text[.appChats] == "2 here")
    #expect(text[.background] == "1 here")
    #expect(text[.memory]?.hasSuffix(" here") == true, "\(text[.memory] ?? "none")")
    #expect(rows.allSatisfy { $0.state == .here }, "\(rows.filter { $0.state != .here }.map { $0.title + ": " + $0.text })")
    var input = BackendCloudStatusLineInput(snapshot: .init(phase: .signedIn, gate: .init(features: ["cloud"], storageEntitled: true)))
    input.placement = rows
    #expect(BackendCloudStatusLineBuilder.build(input).text != "Some things are still coming to this Mac")
    try await account.signOut()
    await reader.stop()
    await b.close()
  }

  static func record(_ domain: String, _ source: String, _ n: Int, device: String) throws -> CloudOperation {
    let id = UUID().uuidString.lowercased()
    let value = CloudValue(.object([.init("n", .string(String(n))), .init("source", .string(source))]))
    // Code: one record per project, the way the code owner keeps one source per project.
    let entity = domain == "backup" ? "project-\(n)" : UUID().uuidString.lowercased()
    return CloudOperation(v: 1, opId: id, originDevice: device, domain: domain, entityId: entity, revision: id, parents: [],
      kind: .put, source: .init(sourceId: source, recordId: source + "-\(n)"), createdAt: 1, payload: value,
      payloadHash: DeckMemoryFiles.hash(try CloudWire.canonical(value)))
  }

  /// A Mac's owner for one domain, as the engine sees it: it places what it is handed and counts what it holds.
  actor KindAdapter: CloudDomainAdapter {
    nonisolated let inventoryRows: [String]
    let domain: String, sources: [String], perProject: Bool
    var rows: [String: CloudOperation] = [:]
    init(domain: String, sources: [String], perProject: Bool) {
      self.domain = domain; self.sources = sources; self.perProject = perProject; inventoryRows = ["I01"]
    }
    func sourceInventory() async throws -> [CloudSourceInventory] {
      var listed = sources.map { source in CloudSourceInventory(sourceId: source, inventoryRow: "I01", domain: domain,
        items: rows.values.filter { $0.source.sourceId == source }.count, bytes: 0, complete: true, blockedReasons: []) }
      if perProject {
        listed += Set(rows.values.map(\.entityId)).map { CloudSourceInventory(sourceId: $0, inventoryRow: "I01", domain: domain, items: 1, bytes: 0,
          complete: true, blockedReasons: []) }
      }
      return listed
    }
    func snapshot(cut: CloudSnapshotCut) async throws -> CloudDomainSnapshot { .init(cut: cut, operations: [], files: [], coverage: []) }
    func changes(after: String?) async -> AsyncThrowingStream<CloudOperation, Error> { AsyncThrowingStream { $0.finish() } }
    func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudPreparedImport {
      .init(preparationId: UUID().uuidString.lowercased(), operations: operations, files: files)
    }
    func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt {
      for op in prepared.operations { rows[op.opId] = op }
      return .init(preparationId: prepared.preparationId, inventoryRow: "I01",
        results: prepared.operations.map { CloudItemResult(entityId: $0.entityId, status: .applied) },
        counts: .init(domains: 1, records: prepared.operations.count, files: 0, bytes: 0, blocked: 0))
    }
    func verify(_ receipt: CloudImportReceipt) async throws -> CloudVerification { .init(verified: true, counts: receipt.counts, reasons: []) }
  }

  @Test func retainedInstructionFileIsNotHereUntilTheOwnerPlacesItAndDiskStillMatches() async throws {
    let f = try CloudBootFilesFixture()
    defer { f.close() }
    _ = try f.folder("A/project")
    try f.write("A/project/CLAUDE.md", "# Project rule\nUse the real owner.\n")
    let a = try await f.mac("A", device: f.deviceA, places: [f.project("project", "A/project")])
    let b = try await f.mac("B", device: f.deviceB, places: [])
    let operations = try await CloudBootFilesFixture.snapshot(a).operations
    let plan = try await b.validateIncoming(operations, files: [])
    _ = try await b.applyPrepared(plan, origin: .init(deviceId: f.deviceA, sequence: .init(1)))
    let retained = try await b.releasedPlacementMeasurement()
    #expect(retained.counts.arrivedItems == .zero)
    #expect(retained.counts.waitingItems.value > 0)
    _ = try f.folder("B/project")
    try await b.setPlaces([f.project("project", "B/project")])
    try await b.refresh()
    #expect(f.text("B/project/CLAUDE.md") == f.text("A/project/CLAUDE.md"))
    #expect(try await b.releasedPlacementMeasurement().counts.arrivedItems.value == 1)
    try await b.setPlaces([f.project("project", "B/project", chosen: false)])
    #expect(try await b.releasedPlacementMeasurement().counts.arrivedItems == .zero)
    try await b.setPlaces([f.project("project", "B/project")])
    try FileManager.default.removeItem(at: f.url("B/project/CLAUDE.md"))
    try FileManager.default.createSymbolicLink(at: f.url("B/project/CLAUDE.md"), withDestinationURL: f.url("A/project/CLAUDE.md"))
    #expect(try await b.releasedPlacementMeasurement().counts.arrivedItems == .zero)
    await a.stop(); await b.stop()
  }

  @Test func partialOwnersPreventTheExistingLineFromSayingEverythingIsDone() throws {
    var input = BackendCloudStatusLineInput(snapshot: .init(phase: .signedIn,
      gate: .init(features: ["cloud"], storageEntitled: true)))
    input.placement = CloudReleasedProgress.rows([], caughtUp: true)
    let line = BackendCloudStatusLineBuilder.build(input)
    #expect(line.text == "Some things are still coming to this Mac")
    #expect(line.kind == .checking)
  }
}
