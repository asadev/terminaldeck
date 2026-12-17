import CryptoKit
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Synthetic receipts and temporary actual owner stores. These tests require the declared G37
/// provider at join; no fixture supplies an alternative field/link writer.
@Suite("ArrivalG75Tests", .serialized)
struct ArrivalG75Tests: Sendable {
  private static let device = "50000000-0000-4000-8000-000000000001"
  private static let author = "50000000-0000-4000-8000-000000000002"
  private static let subject = String(repeating: "7", count: 64)
  private static let time: Int64 = 1_800_000_000_000
  private enum Fault: Error, Equatable { case unavailable, readback, storage }

  private struct Side: Sendable {
    let root: URL
    let account: CloudBrainAgentsAccount
    let tasks: BackendTaskStore
    let records: CloudBrainAgentsStore
    let origins: CloudBrainRecordOrigins
    let owner: BackendCloudKindsTasks
    let adapter: CloudBrainRecordAdapter
    let attachment = CloudArrivalWriteLifetime()
  }

  private actor Probe {
    var events: [String] = []
    func add(_ name: String) { events.append(name) }
    func values() -> [String] { events }
  }

  private final class Grant: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    func revoke() { lock.withLock { active = false } }
    func allowed() -> Bool { lock.withLock { active } }
  }

  /// No sleep or polling: an actual owner dependency can be suspended immediately before
  /// the synchronous writer, then resumed after cancellation or a competing owner edit.
  private actor Barrier {
    private var armed = false
    private var entered = false
    private var released = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    func arm() { armed = true }
    func hold() async {
      guard armed, !released else { return }
      entered = true
      observer?.resume(); observer = nil
      await withCheckedContinuation { waiting = $0 }
    }
    func started() async {
      if entered { return }
      await withCheckedContinuation { observer = $0 }
    }
    func release() { released = true; waiting?.resume(); waiting = nil }
  }

  private func side(projects: @escaping @Sendable () async -> [BackendCloudKindsProject]? = { [] },
    fault: (@Sendable (String) throws -> Void)? = nil, accountLifetime: CloudArrivalWriteLifetime? = nil) async throws -> Side {
    let root = Bundle(for: ArrivalB10CompositionTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g75-" + UUID().uuidString.lowercased())
    let account = try CloudBrainAgentsAccount(subjectHash: Self.subject, deviceID: Self.device)
    let cloud = root.appendingPathComponent("cloud")
    let records = try CloudBrainAgentsStore(directory: cloud.appendingPathComponent(Self.subject + "/kinds"),
      account: account, clock: .service { Self.time }, fault: fault)
    let origins = try CloudBrainRecordOrigins(cloudFolder: cloud, account: Self.subject)
    let tasks = BackendTaskStore(persistence: try .init(directory: root.appendingPathComponent("tasks"), ownership: .exclusive))
    try await tasks.start()
    try await tasks.cloudAttach(account)
    let owner = BackendCloudKindsTasks(store: tasks, projects: projects)
    owner.configureDeleteRule(gate: { true }, macNames: { _ in "Synthetic computer" }, serviceTime: { Self.time })
    let adapter = try owner.adapter(store: records, account: account, origins: origins)
    let side = Side(root: root, account: account, tasks: tasks, records: records, origins: origins, owner: owner, adapter: adapter)
    let lifetime = accountLifetime ?? side.attachment
    try await tasks.arrivalActivate(account: account, keyEpoch: 1, lifetime: lifetime, enabled: { true })
    let authority = BackendArrivalW5Browser.Authority(lifetime: lifetime, current: {})
    let run = try BackendArrivalHistory.entry(Self.runRecord(), revision: .init(id: UUID().uuidString.lowercased(),
      parents: [], deviceId: Self.author, modifiedAt: Self.time - 10, keyEpoch: 1))
    let history = BackendArrivalHistory(ports: .init(inventory: { throw CloudFailure.unavailable },
      authorize: { try await authority.check() }, disposition: { _ in .required }, isPublished: { _ in false },
      filesVerified: { $0.files.isEmpty }, mergeRetaining: { try await tasks.arrivalHistoryMerge($0, authority: authority) },
      verify: { try await tasks.arrivalHistoryVerify($0, authority: authority) }, removal: { _ in throw CloudFailure.unavailable }))
    _ = try await history.place(run)
    return side
  }

  private func remove(_ side: Side) { try? FileManager.default.removeItem(at: side.root) }
  private func origin() -> CloudImportOrigin { .init(deviceId: Self.author, sequence: .zero, committedAt: Self.time) }
  private func key(_ entity: String = "task:local:one") throws -> CloudBrainRecordKey {
    try .init(domain: "tasks", entity: entity)
  }
  private static func runRecord() -> BackendArrivalHistory.Record {
    .init(category: .taskRun, id: "run-one", value: CloudValue(.object([
      .init("id", .string("run-one")), .init("agent_id", .string("fixture-agent")),
      .init("session_id", .string("past-fixture-session")), .init("started_at", .number(Double(time - 10))),
      .init("running", .bool(false))])))
  }

  private func links(_ count: Int = 1) -> BackendArrivalRecords.TaskLinks {
    .init(comments: CloudValue(.array((0..<count).map { index in
      .object([.init("id", .string("comment-" + String(index))), .init("value", .string("Original comment " + String(index))),
        .init("changedAt", .number(Double(Self.time - 10)))])
    })), attachments: ["attachment-one"], runHistory: [Self.runRecord().recordId])
  }

  private func operation(entity: String = "task:local:one", revision: String = UUID().uuidString.lowercased(),
    title: String = "Original task", parents: [String] = [], source: String = BackendCloudKindsTasks.sourceID,
    sourceRecord: String? = nil, domain: String = "tasks", linkValue: BackendArrivalRecords.TaskLinks? = nil) throws -> CloudOperation {
    let id = BackendCloudKindsTasks.kind.id(of: entity) ?? "local:one"
    let external = id.hasPrefix("local:") ? String(id.dropFirst("local:".count)) : "one"
    let original = linkValue ?? links()
    let attachments = original.attachments.map { NativeRPCValue.object([
      .init("id", .string($0)), .init("kind", .string("link")), .init("url", .string("https://fixture.test/" + $0))]) }
    let cut = NativeRPCValue.object([.init("v", .number(1)), .init("taskId", .string(id)),
      .init("attachments", .array(original.attachments.map(NativeRPCValue.string))),
      .init("runHistory", .array(original.runHistory.map(NativeRPCValue.string))),
      .init("files", .array(original.attachments.map { .object([.init("id", .string($0)), .init("linked", .bool(true))]) }))])
    let fields: [String: NativeRPCValue] = ["id": .string(id), "keyId": .string("local"),
      "externalTaskId": .string(external), "title": .string(title), "place": .string("tasks"), "$exists": .bool(true),
      "detail": .object([.init("comments", original.comments.raw), .init("attachments", .array(attachments)),
        .init(BackendTaskArrivalLinks.cutKey, cut)])]
    let table = BackendCloudKindsTasks.table
    let version = CloudBrainMergeVersion(table: table.version, minTable: table.version, baseline: false,
      fields: fields, stamps: Dictionary(uniqueKeysWithValues: fields.keys.map { ($0, .init(time: Self.time - 10, op: revision)) }))
    let payload = CloudValue(version.payload())
    return .init(v: 1, opId: revision, originDevice: Self.author, domain: domain, entityId: entity,
      revision: revision, parents: parents, kind: .put, source: .init(sourceId: source, recordId: sourceRecord ?? entity),
      createdAt: Self.time - 10, payload: payload, payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(payload)))
  }

  private func revision(_ operation: CloudOperation) throws -> CloudBrainMergeRevision {
    .init(node: .init(opId: operation.opId, parents: operation.parents, device: operation.originDevice,
      time: operation.createdAt, baseline: false), version: try .init(payload: operation.payload.raw))
  }

  private func operation(_ revision: CloudBrainMergeRevision, entity: String = "task:local:one") throws -> CloudOperation {
    let payload = CloudValue(revision.version.payload())
    return .init(v: 1, opId: revision.opId, originDevice: revision.node.device, domain: "tasks", entityId: entity,
      revision: revision.opId, parents: revision.parents, kind: .put,
      source: .init(sourceId: BackendCloudKindsTasks.sourceID, recordId: entity), createdAt: revision.time,
      payload: payload, payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(payload)))
  }

  /// The test's file owner independently opens each delivered file and matches its receipt digest.
  /// Its link readback reopens the real task store, not a value saved by the capture callback.
  private func supplier(_ side: Side, originals: [CloudOperation], value: BackendArrivalRecords.TaskLinks? = nil,
    probe: Probe = .init(), readyBarrier: Barrier? = nil,
    check: @escaping @Sendable () async throws -> Void = {},
    readback: (@Sendable (String) async throws -> BackendArrivalRecords.TaskLinks)? = nil) throws -> BackendArrivalE2Tasks.Links {
    let expected = value ?? links()
    let ids = Set(originals.map(\.revision))
    let files = side.root.appendingPathComponent("delivered-files")
    try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
    let receipts = try Dictionary(uniqueKeysWithValues: (expected.attachments + expected.runHistory).map { id in
      let bytes = Data(("Delivered original bytes: " + id).utf8)
      let url = files.appendingPathComponent(id)
      try bytes.write(to: url, options: .atomic)
      return (id, (url, CloudSyncBytes.hash(bytes), bytes.count))
    })
    return .init(check: { await probe.add("check"); try await check() }, capture: { operation in
      guard ids.contains(operation.revision) else { throw CloudFailure.unavailable }
      return expected
    }, ready: { _, incoming in
      await probe.add("ready")
      await readyBarrier?.hold()
      for id in incoming.attachments + incoming.runHistory {
        guard let (url, hash, size) = receipts[id], let bytes = try? Data(contentsOf: url),
          bytes.count == size, CloudSyncBytes.hash(bytes) == hash else { return false }
      }
      return true
    }, readback: { entity in
      await probe.add("readback")
      if let readback { return try await readback(entity) }
      guard let id = BackendCloudKindsTasks.kind.id(of: entity) else { throw Fault.readback }
      let reopened = BackendTaskStore(persistence: try .init(directory: side.root.appendingPathComponent("tasks"), ownership: .readOnly))
      try await reopened.start()
      try await reopened.cloudAttach(side.account)
      guard let row = try await reopened.byID(id) else { throw Fault.readback }
      return try BackendTaskArrivalLinks.read(row.value)
    })
  }

  private func source(_ side: Side, _ supplier: BackendArrivalE2Tasks.Links) throws -> BackendArrivalRecords.Source {
    try BackendArrivalRecords.tasks(owner: side.owner, store: side.records, account: side.account,
      origins: side.origins, keyEpoch: 1, links: supplier, lifetime: side.attachment)
  }
  private func collect(_ source: BackendArrivalRecords.Source) async throws -> [BackendArrivalRecords.Page] {
    var result: [BackendArrivalRecords.Page] = []
    for try await page in await source.pages(cut: .init(snapshotId: UUID().uuidString.lowercased(), at: Self.time, watermarks: [:])) {
      result.append(page)
    }
    return result
  }
  private func replaced(_ entry: ArrivalEntry, record: String? = nil, version: String? = nil,
    payload: CloudValue? = nil, sha: String? = nil, removed: ArrivalRemoval? = nil) -> ArrivalEntry {
    .init(kind: entry.kind, recordId: record ?? entry.recordId, projectId: entry.projectId, rootId: entry.rootId,
      versionId: version ?? entry.versionId, parents: entry.parents, originDeviceId: entry.originDeviceId,
      modifiedAt: entry.modifiedAt, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch, platforms: entry.platforms,
      payloadType: entry.payloadType, payload: payload ?? entry.payload, rawBytes: entry.rawBytes,
      rawSha256: sha ?? entry.rawSha256, slices: entry.slices, removed: removed)
  }

  @Test func actualOwnerAppliesFieldsAndExactOriginalLinksTogether() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(), expected = links()
    let probe = Probe()
    let source = try source(side, supplier(side, originals: [operation], probe: probe))
    #expect(source.taskPlacement == nil)
    let entry = try source.entry(operation)
    let result = try await source.apply(entry, origin: origin(), lifetime: side.attachment)
    #expect(result.verified)
    let actual = try await side.tasks.arrivalReadLinks(taskId: "local:one")
    #expect(try BackendArrivalE2Tasks.equal(actual, expected))
    let row = try #require(try await side.tasks.byID("local:one"))
    #expect(row.value["title"].string == "Original task")
    #expect(row.value["stopped"].bool == true && row.sessionID == nil)
    #expect(await probe.values().filter { $0 == "ready" }.count == 2)
    #expect(await probe.values().filter { $0 == "readback" }.count == 1)
  }

  @Test func atomicSourceWithoutTaskLocalStillUsesTheActualOwner() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation()
    let source = try source(side, supplier(side, originals: [operation]))
    #expect(CloudArrivalWriteLifetime.current == nil)
    let result = try await source.apply(source.entry(operation), origin: origin())
    #expect(result.verified)
    let reopened = BackendTaskStore(persistence: try .init(directory: side.root.appendingPathComponent("tasks"), ownership: .readOnly))
    try await reopened.start()
    try await reopened.cloudAttach(side.account)
    #expect(try await reopened.byID("local:one")?.value["title"].string == "Original task")
    #expect(try BackendArrivalE2Tasks.equal(BackendTaskArrivalLinks.read(try #require(try await reopened.byID("local:one")).value), links()))
  }

  @Test(arguments: ["missing-attachment", "corrupt-attachment", "missing-run", "corrupt-run"])
  func missingOrCorruptDeliveredBytesCannotCommit(damage: String) async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(), probe = Probe()
    let source = try source(side, supplier(side, originals: [operation], probe: probe))
    let file = side.root.appendingPathComponent("delivered-files/" + (damage.hasSuffix("run") ? Self.runRecord().recordId : "attachment-one"))
    if damage.hasPrefix("corrupt") { try Data("unrelated bytes".utf8).write(to: file) }
    else { try FileManager.default.removeItem(at: file) }
    await #expect(throws: CloudFailure.unavailable) { try await source.apply(source.entry(operation), origin: origin()) }
    #expect(try await side.tasks.byID("local:one") == nil)
    #expect(try side.records.graph(key()).nodes.isEmpty)
    #expect(await probe.values().filter { $0 == "readback" }.isEmpty)
  }

  @Test func wrongIndependentlyReopenedLinksCannotVerifyAnAppliedField() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(), wrong = BackendArrivalRecords.TaskLinks(comments: .init(.array([])), attachments: [], runHistory: [])
    let source = try source(side, supplier(side, originals: [operation], readback: { _ in wrong }))
    await #expect(throws: ArrivalReceiveFailure.ownerVerification) { try await source.apply(source.entry(operation), origin: origin()) }
  }

  @Test func unreadableIndependentReadbackIsFailureRatherThanSuccess() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation()
    let source = try source(side, supplier(side, originals: [operation], readback: { _ in throw Fault.readback }))
    await #expect(throws: Fault.readback) { try await source.apply(source.entry(operation), origin: origin()) }
  }

  @Test func supplierFailureDoesNotBecomeAnEmptyTaskOrInventory() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation()
    let source = try source(side, supplier(side, originals: [operation], check: { throw Fault.unavailable }))
    await #expect(throws: Fault.unavailable) { try await source.inventory() }
    await #expect(throws: Fault.unavailable) { try await source.apply(source.entry(operation), origin: origin()) }
    #expect(try await side.tasks.all(includeTrash: true).isEmpty)
    #expect(try side.records.graph(key()).nodes.isEmpty)
  }

  @Test func trueZeroIsExplicitCoverageWithNoInventedLinks() async throws {
    let side = try await side(); defer { remove(side) }
    let probe = Probe()
    let source = try source(side, supplier(side, originals: [], probe: probe))
    let inventory = try await source.inventory()
    #expect(inventory.count == 1 && inventory[0].complete && inventory[0].items == 0 && inventory[0].bytes == 0)
    let pages = try await collect(source)
    #expect(pages.flatMap(\.entries).isEmpty)
    #expect(pages.flatMap(\.coverage).count == 1 && pages.flatMap(\.coverage).allSatisfy(\.complete))
    #expect(await probe.values().allSatisfy { $0 == "check" })
  }

  @Test func unstartedOwnerIsUnavailableRatherThanZero() async throws {
    let side = try await side(); defer { remove(side) }
    let dormant = BackendTaskStore(persistence: try .init(directory: side.root.appendingPathComponent("unstarted"), ownership: .exclusive))
    let owner = BackendCloudKindsTasks(store: dormant, projects: { [] })
    let source = try BackendArrivalRecords.tasks(owner: owner, store: side.records, account: side.account,
      origins: side.origins, keyEpoch: 1, links: supplier(side, originals: []), lifetime: side.attachment)
    await #expect(throws: (any Error).self) { try await source.inventory() }
  }

  @Test func unavailableProjectContextCannotBeClaimedAsACompleteEmptySource() async throws {
    let side = try await side(projects: { nil }); defer { remove(side) }
    let source = try source(side, supplier(side, originals: []))
    await #expect(throws: CloudFailure.unavailable) { try await source.inventory() }
    #expect(try side.records.graph(key()).nodes.isEmpty)
  }

  @Test func unreadableRecordJournalCannotBecomeZeroCoverage() async throws {
    let side = try await side(); defer { remove(side) }
    let source = try source(side, supplier(side, originals: []))
    try FileManager.default.moveItem(at: side.records.file, to: side.records.file.appendingPathExtension("held"))
    await #expect(throws: (any Error).self) { try await source.inventory() }
  }

  @Test func importedAndReplacedOriginalsKeepMetadataAndExactLinkCut() async throws {
    let side = try await side(); defer { remove(side) }
    let row = NativeRPCValue.object([.init("id", .string("local:one")), .init("keyId", .string("local")),
      .init("externalTaskId", .string("one")), .init("title", .string("Older original")), .init("place", .string("tasks"))])
    let priorRevision = try #require(try side.records.capture(key(), local: row, table: BackendCloudKindsTasks.table,
      opId: UUID().uuidString.lowercased(), device: Self.author, baseline: false))
    let nextRevision = try #require(try side.records.capture(key(), local: row.setting("title", .string("Current original")),
      table: BackendCloudKindsTasks.table, opId: UUID().uuidString.lowercased(), device: Self.author, baseline: false))
    let old = try operation(priorRevision), current = try operation(nextRevision)
    let imported = try operation(entity: "task:local:remote")
    try side.records.receive(key(imported.entityId), [revision(imported)], table: BackendCloudKindsTasks.table)
    let source = try source(side, supplier(side, originals: [old, current, imported]))
    let entries = try await collect(source).flatMap(\.entries)
    #expect(Set(entries.map(\.versionId)) == Set([old.revision, current.revision, imported.revision]))
    let prior = try #require(entries.first { $0.versionId == old.revision })
    let latest = try #require(entries.first { $0.versionId == current.revision })
    #expect(prior.originDeviceId == Self.author && prior.modifiedAt == old.createdAt)
    #expect(latest.parents == [old.revision])
    #expect(prior.payload.raw["comments"] == links().comments.raw)
    #expect(try JSONDecoder().decode(CloudOperation.self,
      from: CloudWire.canonical(CloudValue(prior.payload.raw["legacyOperation"]))) == old)
    #expect(try side.records.graph(key()).nodes.count == 2)
  }

  @Test func prunedOriginalCannotBeReconstructedFromCurrentFields() async throws {
    let side = try await side(); defer { remove(side) }
    let old = try operation(title: "Lost original"), current = try operation(title: "Visible current", parents: [old.revision])
    // The retained base's merge store prunes an imported parent's payload. A known node is
    // not its original body; the source must preserve unknown coverage instead of restamping it.
    try side.records.receive(key(), [revision(old), revision(current)], table: BackendCloudKindsTasks.table)
    let source = try source(side, supplier(side, originals: [old, current]))
    await #expect(throws: CloudFailure.unavailable) { try await source.inventory() }
  }

  @Test func missingOriginalLinkRevisionRefusesAnOtherwiseReadableJournal() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation()
    try side.records.receive(key(), [revision(operation)], table: BackendCloudKindsTasks.table)
    let source = try source(side, supplier(side, originals: []))
    await #expect(throws: CloudFailure.unavailable) { try await source.inventory() }
  }

  @Test func noCommentHistoryCapIsIntroducedByTheAtomicSource() async throws {
    let side = try await side(); defer { remove(side) }
    let originals = links(151), operation = try operation(linkValue: originals)
    let source = try source(side, supplier(side, originals: [operation], value: originals))
    let entry = try source.entry(operation)
    #expect(entry.payload.raw["comments"].elements?.count == 151)
    _ = try await source.apply(entry, origin: origin())
    #expect(try BackendArrivalE2Tasks.equal(try await side.tasks.arrivalReadLinks(taskId: "local:one"), originals))
  }

  @Test func descendantUpdateCanCompareItsRetainedParentUnderTheSameRecordLease() async throws {
    let side = try await side(); defer { remove(side) }
    let first = try operation(title: "First"), second = try operation(title: "Descendant", parents: [first.revision])
    let source = try source(side, supplier(side, originals: [first, second]))
    _ = try await source.apply(source.entry(first), origin: origin())
    let result = try await source.apply(source.entry(second), origin: origin())
    #expect(result.verified)
    #expect(try await side.tasks.byID("local:one")?.value["title"].string == "Descendant")
    #expect(try BackendArrivalE2Tasks.equal(try await side.tasks.arrivalReadLinks(taskId: "local:one"), links()))
  }

  @Test(arguments: ["crm-task:crm:one", "task-system:cts-one", "task-link:crm", "task:foreign:one"])
  func eachUnfencedWriterIsPreciselyUnavailable(entity: String) async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(entity: entity), original = links(), probe = Probe()
    let source = try source(side, supplier(side, originals: [operation], probe: probe))
    let expected: BackendArrivalRecords.TaskWriterUnavailable
    if entity.hasPrefix("crm-task:") { expected = .crm }
    else if entity.hasPrefix("task-system:") { expected = .system }
    else if entity.hasPrefix("task-link:") { expected = .link }
    else { expected = .primary }
    #expect(throws: expected) { try source.entry(operation) }
    // A compatible legacy encoder can describe these records, but cannot confer writer authority.
    let legacy = try BackendArrivalRecords.tasks(adapter: side.adapter, keyEpoch: 1,
      links: { _ in original }, place: { _, _ in throw Fault.unavailable })
    let entry = try legacy.entry(operation)
    await #expect(throws: expected) { try await source.apply(entry, origin: origin()) }
    #expect(await probe.values().isEmpty)
    #expect(try side.records.graph(key(entity)).nodes.isEmpty)
  }

  @Test(arguments: ["adapter", "legacy-store", "field-owner"])
  func oldFactoriesRemainAdditiveWithoutClaimingAtomicAuthority(factory: String) async throws {
    let side = try await side(); defer { remove(side) }
    let original = links(), operation = try operation(), probe = Probe()
    let capture: @Sendable (CloudOperation) throws -> BackendArrivalRecords.TaskLinks = { _ in original }
    let place: @Sendable (String, BackendArrivalRecords.TaskLinks) async throws -> Bool = { _, _ in
      await probe.add("legacy-place"); return true
    }
    let source: BackendArrivalRecords.Source
    switch factory {
    case "adapter": source = try BackendArrivalRecords.tasks(adapter: side.adapter, keyEpoch: 1, links: capture, place: place)
    case "legacy-store": source = try BackendArrivalRecords.tasks(owner: side.tasks, account: side.account,
      projects: nil, keyEpoch: 1, links: capture, place: place)
    default: source = try BackendArrivalRecords.tasks(owner: side.owner, store: side.records,
      account: side.account, origins: side.origins, keyEpoch: 1, links: capture, place: place)
    }
    #expect(source.taskPlacement != nil)
    await #expect(throws: ArrivalReceiveFailure.unsupportedPlacement) {
      try await source.apply(source.entry(operation), origin: origin(), lifetime: side.attachment)
    }
    #expect(await probe.values().isEmpty)
    #expect(try await side.tasks.all(includeTrash: true).isEmpty)
  }

  @Test func ordinaryLegacyCallerRetainsItsExistingApplyAndPlacementBehavior() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(), original = links(), probe = Probe()
    let legacy = try BackendArrivalRecords.tasks(owner: side.owner, store: side.records, account: side.account,
      origins: side.origins, keyEpoch: 1, links: { _ in original }, place: { entity, incoming in
        #expect(entity == operation.entityId)
        #expect((try? BackendArrivalE2Tasks.equal(incoming, original)) == true)
        await probe.add("legacy-place")
        return true
      })
    let result = try await legacy.apply(legacy.entry(operation), origin: origin())
    #expect(result.verified)
    #expect(await probe.values() == ["legacy-place"])
    #expect(try await side.tasks.byID("local:one")?.value["title"].string == "Original task")
  }

  @Test(arguments: ["record", "version", "hash", "payload"])
  func wrongOriginalCannotReachTheOwner(field: String) async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(), probe = Probe()
    let source = try source(side, supplier(side, originals: [operation], probe: probe))
    let entry = try source.entry(operation)
    let altered: ArrivalEntry
    switch field {
    case "record": altered = replaced(entry, record: "task:local:other")
    case "version": altered = replaced(entry, version: UUID().uuidString.lowercased())
    case "hash": altered = replaced(entry, sha: String(repeating: "0", count: 64))
    default: altered = replaced(entry, payload: CloudValue(entry.payload.raw.setting("fields", .object([]))))
    }
    await #expect(throws: CloudFailure.checksumMismatch) { try await source.apply(altered, origin: origin()) }
    #expect(await probe.values().isEmpty)
    #expect(try side.records.graph(key()).nodes.isEmpty)
  }

  @Test(arguments: ["foreign-source", "foreign-record", "foreign-domain"])
  func wrongOperationSourceIsRefusedBeforeLinkReads(change: String) async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(source: change == "foreign-source" ? "not-task-list" : BackendCloudKindsTasks.sourceID,
      sourceRecord: change == "foreign-record" ? "task:local:other" : nil, domain: change == "foreign-domain" ? "settings" : "tasks")
    let probe = Probe(), source = try source(side, supplier(side, originals: [operation], probe: probe))
    #expect(throws: CloudFailure.invalidRequest) { try source.entry(operation) }
    #expect(await probe.values().isEmpty)
  }

  @Test func mismatchedAccountCannotBindTheActualWriter() async throws {
    let side = try await side(); defer { remove(side) }
    let other = try CloudBrainAgentsAccount(subjectHash: String(repeating: "8", count: 64), deviceID: Self.device)
    #expect(throws: CloudFailure.unsafeConfiguration) {
      try BackendArrivalRecords.tasks(owner: side.owner, store: side.records, account: other,
        origins: side.origins, keyEpoch: 1, links: supplier(side, originals: []), lifetime: side.attachment)
    }
  }

  @Test func cancelledFactoryDoesNotCallAnyLinkSupplier() async throws {
    let side = try await side(); defer { remove(side) }
    let probe = Probe(), supplied = try supplier(side, originals: [], probe: probe)
    side.attachment.invalidate()
    #expect(throws: CancellationError.self) { try source(side, supplied) }
    #expect(await probe.values().isEmpty)
  }

  @Test(arguments: [false, true])
  func accountAndAttachmentCancellationReachTheActualFinalWriter(cancelAccount: Bool) async throws {
    let barrier = Barrier(), account = CloudArrivalWriteLifetime()
    let side = try await side(projects: { await barrier.hold(); return [] }, accountLifetime: account); defer { remove(side) }
    let operation = try operation(), source = try source(side, supplier(side, originals: [operation]))
    let entry = try source.entry(operation)
    await barrier.arm()
    let work = Task { try await source.apply(entry, origin: origin(), lifetime: account) }
    await barrier.started()
    if cancelAccount { account.invalidate() } else { side.attachment.invalidate() }
    await barrier.release()
    await #expect(throws: CancellationError.self) { try await work.value }
    #expect(try await side.tasks.byID("local:one") == nil)
    #expect(try side.records.image(key()).stored == false)
  }

  @Test func taskCancellationCannotCommitFinalOwnerBookkeeping() async throws {
    let barrier = Barrier()
    let side = try await side(projects: { await barrier.hold(); return [] }); defer { remove(side) }
    let operation = try operation(), source = try source(side, supplier(side, originals: [operation]))
    let entry = try source.entry(operation)
    await barrier.arm()
    let work = Task { try await source.apply(entry, origin: origin()) }
    await barrier.started()
    work.cancel()
    await barrier.release()
    await #expect(throws: CancellationError.self) { try await work.value }
    #expect(try await side.tasks.byID("local:one") == nil)
    #expect(try side.records.image(key()).stored == false)
  }

  @Test func cancellationWhileFilesWaitCannotReachTheFieldWriter() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(), barrier = Barrier(), probe = Probe()
    let source = try source(side, supplier(side, originals: [operation], probe: probe, readyBarrier: barrier))
    let entry = try source.entry(operation)
    await barrier.arm()
    let work = Task { try await source.apply(entry, origin: origin()) }
    await barrier.started()
    side.attachment.invalidate()
    await barrier.release()
    await #expect(throws: CancellationError.self) { try await work.value }
    #expect(try side.records.graph(key()).nodes.isEmpty)
    #expect(await probe.values().filter { $0 == "readback" }.isEmpty)
  }

  @Test func cancellationDuringIndependentVerificationCannotReturnSuccess() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(), original = links()
    let source = try source(side, supplier(side, originals: [operation], readback: { _ in
      side.attachment.invalidate(); return original
    }))
    await #expect(throws: CancellationError.self) { try await source.apply(source.entry(operation), origin: origin()) }
  }

  @Test func originalCallerLeaseCannotBeReplacedBySourceAuthority() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(), probe = Probe()
    let source = try source(side, supplier(side, originals: [operation], probe: probe))
    let entry = try source.entry(operation)
    let caller = BackendArrivalW8Delete.Lease(account: side.attachment, attachment: .init(), allowed: { _ in false })
    await #expect(throws: BackendArrivalW8Delete.Failure.changed) {
      try await BackendArrivalB9KeeperTransactions.$lease.withValue(caller) {
        try await source.apply(entry, origin: origin(), lifetime: side.attachment)
      }
    }
    #expect(await probe.values().isEmpty)
    #expect(try side.records.graph(key()).nodes.isEmpty)
  }

  @Test func revokedCallerGrantDuringReadbackCannotReturnVerified() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(), grant = Grant()
    let source = try source(side, supplier(side, originals: [operation], readback: { _ in
      let actual = try await side.tasks.arrivalReadLinks(taskId: "local:one")
      grant.revoke()
      return actual
    }))
    let entry = try source.entry(operation)
    let caller = BackendArrivalW8Delete.Lease(account: side.attachment, attachment: .init(), allowed: { _ in grant.allowed() })
    await #expect(throws: BackendArrivalW8Delete.Failure.changed) {
      try await BackendArrivalB9KeeperTransactions.$lease.withValue(caller) {
        try await source.apply(entry, origin: origin(), lifetime: side.attachment)
      }
    }
  }

  @Test func unrelatedAccountLeaseIsRefusedBeforeFileOrOwnerAccess() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(), probe = Probe()
    let source = try source(side, supplier(side, originals: [operation], probe: probe))
    let entry = try source.entry(operation)
    let unrelated = BackendArrivalW8Delete.Lease(account: .init(), attachment: .init())
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidAuthority) {
      try await BackendArrivalB9KeeperTransactions.$lease.withValue(unrelated) {
        try await source.apply(entry, origin: origin(), lifetime: side.attachment)
      }
    }
    #expect(await probe.values().isEmpty)
    #expect(try await side.tasks.byID("local:one") == nil)
  }

  @Test func originalCallerAttachmentCancellationIsHeldThroughTheActualWriter() async throws {
    let barrier = Barrier()
    let side = try await side(projects: { await barrier.hold(); return [] }); defer { remove(side) }
    let operation = try operation(), source = try source(side, supplier(side, originals: [operation]))
    let entry = try source.entry(operation), callerAttachment = CloudArrivalWriteLifetime()
    let caller = BackendArrivalW8Delete.Lease(account: side.attachment, attachment: callerAttachment, allowed: { $0 == entry })
    await barrier.arm()
    let work = Task {
      try await BackendArrivalB9KeeperTransactions.$lease.withValue(caller) {
        try await source.apply(entry, origin: origin(), lifetime: side.attachment)
      }
    }
    await barrier.started()
    callerAttachment.invalidate()
    await barrier.release()
    await #expect(throws: CancellationError.self) { try await work.value }
    #expect(try await side.tasks.byID("local:one") == nil)
    #expect(try side.records.image(key()).stored == false)
  }

  @Test func opaqueCallerLeaseCannotSilentlyDropAnotherSourceAttachment() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(), probe = Probe(), account = CloudArrivalWriteLifetime()
    let source = try source(side, supplier(side, originals: [operation], probe: probe))
    let entry = try source.entry(operation), caller = BackendArrivalW8Delete.Lease(account: account, attachment: .init())
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidAuthority) {
      try await BackendArrivalB9KeeperTransactions.$lease.withValue(caller) {
        try await source.apply(entry, origin: origin(), lifetime: account)
      }
    }
    #expect(await probe.values().isEmpty)
    #expect(try side.records.graph(key()).nodes.isEmpty)
  }

  @Test func storageFailureNeverReportsVerifiedAndLeavesNoVisiblePartialTask() async throws {
    let side = try await side(fault: { if $0 == "insert.payload" { throw Fault.storage } }); defer { remove(side) }
    let operation = try operation(), source = try source(side, supplier(side, originals: [operation]))
    await #expect(throws: (any Error).self) { try await source.apply(source.entry(operation), origin: origin()) }
    #expect(try await side.tasks.byID("local:one") == nil)
    #expect(try side.records.image(key()).stored == false)
  }

  @Test func stoppedRecordsDrainStagingWithoutAnyFinalLinkOrFieldWrite() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(), probe = Probe()
    let source = try source(side, supplier(side, originals: [operation], probe: probe))
    let entry = try source.entry(operation), records = records(source, lifetime: side.attachment)
    try await records.verifiedOrigin(origin())
    try await records.stage(entry: entry)
    try await records.write(entry: entry, offset: .zero, bytes: CloudWire.canonical(entry.payload))
    await records.stop()
    await #expect(throws: CancellationError.self) { try await records.verifyAndCommit(entry: entry) }
    #expect(try await side.tasks.byID("local:one") == nil)
    #expect(await probe.values().isEmpty)
  }

  @Test func abandoningOnlyTheNamedStageLeavesTheOtherStageUsable() async throws {
    let side = try await side(); defer { remove(side) }
    let first = try operation(title: "First"), second = try operation(title: "Second", parents: [first.revision])
    let source = try source(side, supplier(side, originals: [first, second]))
    let entry = try source.entry(first), next = try source.entry(second), records = records(source, lifetime: side.attachment)
    try await records.verifiedOrigin(origin())
    try await records.stage(entry: entry)
    try await records.write(entry: entry, offset: .zero, bytes: CloudWire.canonical(entry.payload))
    try await records.stage(entry: next)
    try await records.write(entry: next, offset: .zero, bytes: CloudWire.canonical(next.payload))
    await records.abandon(entry: entry)
    await #expect(throws: ArrivalFailure.checksumMismatch) { try await records.verifyAndCommit(entry: entry) }
    // Supply the retained parent to the real merge store; abandoning staging must not invent it.
    try side.records.receive(key(), [revision(first)], table: BackendCloudKindsTasks.table)
    let receipt = try await records.verifyAndCommit(entry: next)
    #expect(receipt.versionId == second.revision)
    #expect(try await side.tasks.byID("local:one")?.value["title"].string == "Second")
    await records.stop()
  }

  @Test func oldStopCannotRevokeANewerSourceLifetime() async throws {
    let old = try await side(), new = try await side(); defer { remove(old); remove(new) }
    let operation = try operation(), oldSource = try source(old, supplier(old, originals: [operation]))
    let newSource = try source(new, supplier(new, originals: [operation]))
    let oldRecords = records(oldSource, lifetime: old.attachment)
    await oldRecords.stop()
    let result = try await newSource.apply(newSource.entry(operation), origin: origin())
    #expect(result.verified && new.attachment.isActive && !old.attachment.isActive)
    #expect(try await new.tasks.byID("local:one") != nil)
  }

  @Test func sourceDoesNotInstallAnObservationOrStartBackgroundWork() async throws {
    let side = try await side(); defer { remove(side) }
    let probe = Probe(), original = try operation()
    _ = try source(side, supplier(side, originals: [original], probe: probe))
    #expect(await probe.values().isEmpty)
    #expect(try await side.tasks.all(includeTrash: true).isEmpty)
  }

  @Test func revokedSnapshotCannotYieldEvenItsFinalZeroCoverage() async throws {
    let side = try await side(); defer { remove(side) }
    let source = try source(side, supplier(side, originals: []))
    var iterator = await source.pages(cut: .init(snapshotId: UUID().uuidString.lowercased(), at: Self.time, watermarks: [:])).makeAsyncIterator()
    side.attachment.invalidate()
    await #expect(throws: CancellationError.self) { try await iterator.next() }
  }

  @Test(arguments: ["off", "legacy", "free", "absent-owner"])
  func discoveryDoesNotConstructTaskSourcesOutsideItsExistingGate(mode: String) async throws {
    let side = try await side(); defer { remove(side) }
    let probe = Probe(), supplied = try supplier(side, originals: [], probe: probe)
    let url = try #require(URL(string: "https://arrival-g75.test/v1"))
    let transport = try CloudArrivalTransport(endpoint: .init(base: url, environment: .test, objectHosts: ["arrival-g75.test"]),
      subject: .init(issuer: url.absoluteString, sub: Self.author), auth: SyntheticAuth(),
      http: SyntheticHTTP { request in
        await probe.add("http")
        if mode == "legacy" { return .init(status: 404, body: Data()) }
        let id = try #require(request.value(forHTTPHeaderField: "X-TD-Request"))
        let capabilities = ArrivalCapabilities(requestId: id, protocolName: CloudArrivalWire.protocolName,
          enabled: true, storageEntitled: mode != "free", formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
          maxPartBytes: try .init(1_024), maxParts: 100, transfersPerDevice: 1, transfersPerAccount: 1,
          openUploadsPerDevice: 1, controlBodyBytes: CloudArrivalWire.maximumControlBytes,
          storageLimitBytes: try .init(1_024_000), storedBytes: .zero, reservedBytes: .zero,
          unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
        return .init(status: 200, body: try CloudArrivalWire.encode(capabilities))
      }, switches: .init(), discoverFromService: mode != "off", clock: { Self.time })
    let factory: BackendArrivalComposition.MakeEngine?
    if mode == "absent-owner" { factory = nil }
    else {
      factory = { _, _ in
        await probe.add("factory")
        _ = try BackendArrivalRecords.tasks(owner: side.owner, store: side.records, account: side.account,
          origins: side.origins, keyEpoch: 1, links: supplied, lifetime: side.attachment)
        throw Fault.unavailable
      }
    }
    let composition = BackendArrivalComposition(transport: transport, current: { true }, makeEngine: factory)
    let state = try await composition.discover()
    if mode == "absent-owner" {
      guard case .available = state else { Issue.record("The synthetic entitled answer should remain available"); return }
    } else { #expect(state == .legacy) }
    #expect(await composition.engine == nil)
    #expect(await probe.values() == (mode == "off" ? [] : ["http"]))
    await composition.stop()
  }

  @Test func binnedEntriesCannotUseTheTaskImportRoute() async throws {
    let side = try await side(); defer { remove(side) }
    let operation = try operation(), probe = Probe()
    let source = try source(side, supplier(side, originals: [operation], probe: probe))
    let entry = try source.entry(operation), binned = replaced(entry, removed: .init(intentId: UUID().uuidString.lowercased(), by: "ai", at: Self.time))
    await #expect(throws: CloudFailure.unsupportedFormat) { try await source.apply(binned, origin: origin()) }
    #expect(await probe.values().isEmpty)
    #expect(try await side.tasks.all(includeTrash: true).isEmpty)
  }

  @Test(arguments: ["contents", "open", "history", "put-back"])
  func aiBinDenialPrecedesEveryOwnerAndHistoryRead(action: String) async throws {
    let probe = Probe()
    let denied = BackendArrivalW8Delete(deviceId: Self.device, lifetime: .init(), ports: .init(
      check: {}, syncEnabled: { _ in true }, mark: { _, _ in nil }, target: { _ in nil },
      owners: { await probe.add("owners"); throw Fault.unavailable },
      manuals: { await probe.add("manuals"); throw Fault.unavailable },
      history: { _, _ in await probe.add("history"); throw Fault.unavailable },
      publish: { _, _ in await probe.add("publish"); throw Fault.unavailable }, sourceChanged: { _ in }, macName: { _ in "Synthetic" }))
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) {
      switch action {
      case "contents": _ = try await denied.contents(allowBin: false)
      case "open": _ = try await denied.open("tasks|local:one", version: nil, allowBin: false)
      case "history": _ = try await denied.retainedGroups(projectId: nil, allowBin: false)
      default: _ = try await denied.putBack("group", projectId: nil, allowBin: false)
      }
    }
    #expect(await probe.values().isEmpty)
    await denied.stop()
  }

  private func records(_ source: BackendArrivalRecords.Source, lifetime: CloudArrivalWriteLifetime) -> BackendArrivalComposition.Records {
    .init(resolve: { _, _ in [source] }, current: { true }, keyEpoch: { 1 }, disposition: { _ in .required },
      apply: { source, entry, origin in try await source.apply(entry, origin: origin, lifetime: lifetime) }, writeLifetime: lifetime)
  }

  private struct SyntheticHTTP: ArrivalHTTPPort {
    let reply: @Sendable (URLRequest) async throws -> ArrivalHTTPResponse
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
      let response = try await reply(request)
      #expect(response.body.count <= maximumResponseBytes)
      return response
    }
  }

  private struct SyntheticAuth: CloudAuthenticationPort {
    func credentials() async throws -> CloudAuthSession {
      .init(accessToken: "synthetic-g75", refreshToken: "synthetic-g75", expiresAt: ArrivalG75Tests.time + 100_000,
        user: .init(id: ArrivalG75Tests.author, displayName: "Synthetic"), capabilities: .init(features: []))
    }
    func deviceRegistration() async throws -> CloudDeviceRegistration {
      let key = P256.Signing.PrivateKey()
      let jwk = try CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation)
      return .init(deviceId: ArrivalG75Tests.device, label: "Scratch", platform: .macos,
        appVersion: "0.0", signPublicJwk: jwk, wrapPublicJwk: jwk)
    }
    func signRequest(method: String, pathAndQuery: String, body: Data, timestamp: Int64, requestId: String) async throws -> CloudRequestProof {
      .init(deviceId: ArrivalG75Tests.device, time: timestamp, requestId: requestId, signature: CloudSecretsCrypto.encode(Data(repeating: 4, count: 64)))
    }
  }

}
