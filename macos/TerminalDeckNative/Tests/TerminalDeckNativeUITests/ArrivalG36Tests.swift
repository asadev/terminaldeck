import CryptoKit
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Source-only fixtures over the actual task actor, record graph, archive and keeper. None uses
/// an installed account/provider/service. Test ports stay here and never supply production IO.
@Suite(.serialized)
struct ArrivalG36Tests {
  private static let device = "36111111-1111-4111-8111-111111111111"
  private static let otherDevice = "36222222-2222-4222-8222-222222222222"
  private static let task = "36333333-3333-4333-8333-333333333333"
  private static let file = "36444444-4444-4444-8444-444444444444"
  private static let run = "36555555-5555-4555-8555-555555555555"
  private static let group = "36666666-6666-4666-8666-666666666666"
  private static let now: Int64 = 1_800_000_000_000

  @Test func originalSnapshotRetainsUploadedFileCommentsAndRunLinks() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    let file = try f.upload(Data("original file bytes".utf8))
    _ = try await f.tasks.put(Self.row(attachments: [file]), now: true)
    try await f.tasks.putAgentRun(Self.runRow())
    let original = try await f.capture()
    let links = try await f.tasks.arrivalLinkCapture()(original)
    #expect(links.comments.raw.elements?.count == 2)
    #expect(links.attachments == [Self.file])
    let history = try await f.tasks.arrivalHistoryInventory(keyEpoch: 1, authority: f.authority)
    #expect(links.runHistory == history.entries.map(\.recordId))
    let body = try Self.source(f, capture: { _ in links }).entry(original)
    #expect(body.payload.raw["attachments"].elements == [.string(Self.file)])
    let read = try await f.tasks.arrivalReadAttachment(operation: original, attachmentId: Self.file, offset: 0, maximumBytes: 4096)
    #expect(read == Data("original file bytes".utf8))
  }

  @Test func scheduledCommentTextTravelsWithoutDeliverySchedule() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let op = try await f.capture()
    let detail = try CloudBrainMergeVersion(payload: op.payload.raw).fields["detail"] ?? .null
    #expect(detail["comments"].elements?.count == 2)
    #expect(detail["commentMeta"].isNullish)
    #expect(detail["reminders"].isNullish)
    #expect(detail["recurrenceRule"].isNullish)
  }

  @Test func captureReadsAnOldOriginalAfterTheCurrentTaskChanges() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let old = try await f.capture(), capture = try await f.tasks.arrivalLinkCapture()
    let expected = try capture(old)
    _ = try await f.tasks.update("local:" + Self.task, patch: .object([.init("detail", .object([
      .init("comments", .array([])), .init("attachments", .array([]))
    ]))]), now: true)
    _ = try await f.capture()
    #expect(try BackendArrivalE2Tasks.equal(capture(old), expected))
    #expect(try capture(old).comments.raw.elements?.count == 2)
  }

  @Test func alteredOriginalPayloadCannotBorrowTheSameRevision() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let op = try await f.capture(), capture = try await f.tasks.arrivalLinkCapture()
    let changed = Self.replacing(op, payload: CloudValue(op.payload.raw.setting("unexpected", .bool(true))))
    #expect(throws: (any Error).self) { try capture(changed) }
  }

  @Test func missingOldLinkWitnessNeverBecomesAnEmptyCompleteTask() throws {
    let row = Self.row().setting("detail", .object([.init("comments", .array([])), .init("attachments", .array([]))]))
    #expect(throws: CloudFailure.unavailable) { try BackendTaskArrivalLinks.read(row) }
  }

  @Test func captureCannotCrossAnAccountRebind() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let op = try await f.capture(), capture = try await f.tasks.arrivalLinkCapture()
    let second = try CloudBrainAgentsAccount(subjectHash: String(repeating: "b", count: 64), deviceID: Self.otherDevice)
    let record = try CloudBrainAgentsStore(directory: second.directory(owner: f.root, namespace: "records"), account: second,
      clock: .init(read: { Self.now }))
    _ = try f.owner.adapter(store: record, account: second, origins: f.origins)
    #expect(throws: (any Error).self) { try capture(op) }
  }

  @Test func sameFieldAdapterReservationIsReused() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    let next = try f.owner.adapter(store: f.records, account: f.account, origins: f.origins)
    #expect(next === f.adapter)
  }

  @Test func arrivalAndLegacyUseOneOriginalRunArchive() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    try await f.tasks.putAgentRun(Self.runRow())
    let before = try await f.tasks.cloudTaskVersions()
    let inventory = try await f.tasks.arrivalHistoryInventory(keyEpoch: 1, authority: f.authority)
    let after = try await f.tasks.cloudTaskVersions()
    #expect(inventory.entries.count == 1)
    let held = try #require(after.first { $0.payload.raw["kind"].string == "run" })
    #expect(inventory.entries[0].versionId == held.revision)
    #expect(before.isEmpty || before.contains(held))
    #expect(try await f.tasks.cloudTaskRetained([held]))
  }

  @Test func oldLegacyDetachCannotRetireActiveArrivalArchive() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    await f.tasks.cloudDetach(account: f.account)
    let facts = try await f.tasks.arrivalHistoryEvidence(keyEpoch: 1, authority: f.authority)
    #expect(facts.count == 1)
  }

  @Test func exactDetachEndsTheOwnerStreamAndRevokesItsCapturedReader() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let original = try await f.capture(), capture = try await f.tasks.arrivalLinkCapture()
    let changes = try await f.tasks.arrivalHistoryChanges()
    let waiting = Task { var iterator = changes.makeAsyncIterator(); return try await iterator.next() }
    await f.tasks.arrivalDeactivate(account: f.account, lifetime: f.lifetime)
    #expect(throws: (any Error).self) { try capture(original) }
    await #expect(throws: (any Error).self) { _ = try await waiting.value }
  }

  @Test func staleDetachLeavesReplacementAttachmentAlive() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    await f.tasks.arrivalDeactivate(account: f.account, lifetime: f.lifetime)
    let replacement = CloudArrivalWriteLifetime()
    try await f.tasks.arrivalActivate(account: f.account, keyEpoch: 1, lifetime: replacement, enabled: { true })
    await f.tasks.arrivalDeactivate(account: f.account, lifetime: f.lifetime)
    _ = try await f.tasks.arrivalLinkCapture()
    await f.tasks.arrivalDeactivate(account: f.account, lifetime: replacement)
  }

  @Test(arguments: ["off", "legacy", "free", "absent"])
  func inactivePathsDoNotActivateTheOriginalArchive(_ mode: String) async throws {
    let f = try await Fixture.make(active: false); defer { f.remove() }
    let before = try FileManager.default.contentsOfDirectory(atPath: f.remote.path)
    if mode == "off" || mode == "free" {
      await #expect(throws: CloudFailure.unavailable) {
        try await f.tasks.arrivalActivate(account: f.account, keyEpoch: 1, lifetime: f.lifetime, enabled: { false })
      }
    }
    await #expect(throws: CloudFailure.unavailable) { _ = try await f.tasks.arrivalLinkCapture() }
    #expect(try await f.tasks.cloudTaskVersions().isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.remote.path) == before)
  }

  @Test func readableEmptyOwnerIsExplicitZeroEvidence() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    let inventory = try await f.tasks.arrivalHistoryInventory(keyEpoch: 1, authority: f.authority)
    #expect(inventory.entries.isEmpty)
    #expect(inventory.coverage == [.init(category: .taskRun, items: 0, complete: true)])
    let facts = try await f.tasks.arrivalHistoryEvidence(keyEpoch: 1, authority: f.authority)
    guard case .complete(let items, let bytes, let root) = facts[0].coverage else { Issue.record("Expected witnessed empty archive"); return }
    #expect(items == 0 && bytes == 0 && root.count == 64)
  }

  @Test(arguments: ["directory", "run-file"])
  func missingOwnerRootIsFailureRatherThanZeroEvidence(_ missing: String) async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    try await f.tasks.putAgentRun(Self.runRow())
    _ = try await f.tasks.arrivalHistoryInventory(keyEpoch: 1, authority: f.authority)
    try FileManager.default.removeItem(at: missing == "directory" ? f.remote : f.remote.appendingPathComponent("task-runs.json"))
    await #expect(throws: CloudFailure.unavailable) { _ = try await f.tasks.arrivalHistoryEvidence(keyEpoch: 1, authority: f.authority) }
  }

  @Test func unreadableOriginalFileDoesNotShortenTheAttachmentList() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    let file = try f.upload(Data("bytes".utf8))
    _ = try await f.tasks.put(Self.row(attachments: [file]), now: true)
    try FileManager.default.removeItem(at: f.remote.appendingPathComponent(try #require(file["file"].string)))
    await #expect(throws: (any Error).self) { _ = try await f.capture() }
    #expect(try await f.tasks.byID("local:" + Self.task)?.value["detail"]["attachments"].elements?.count == 1)
  }

  @Test func changedFileBytesCannotUseAnEarlierOriginalProof() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    let file = try f.upload(Data("aaaa".utf8))
    _ = try await f.tasks.put(Self.row(attachments: [file]), now: true)
    let original = try await f.capture()
    try Data("bbbb".utf8).write(to: f.remote.appendingPathComponent(try #require(file["file"].string)))
    await #expect(throws: CloudFailure.checksumMismatch) {
      _ = try await f.tasks.arrivalReadAttachment(operation: original, attachmentId: Self.file, offset: 0, maximumBytes: 4)
    }
  }

  @Test func boundedFileReadsPreserveAllBytesIncludingTheFinalShortRange() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    let bytes = Data((0..<131_077).map { UInt8($0 % 251) }), file = try f.upload(bytes)
    _ = try await f.tasks.put(Self.row(attachments: [file]), now: true)
    let original = try await f.capture()
    var output = Data(), offset: Int64 = 0
    while offset < Int64(bytes.count) {
      let part = try await f.tasks.arrivalReadAttachment(operation: original, attachmentId: Self.file, offset: offset, maximumBytes: 65_536)
      guard !part.isEmpty else { Issue.record("Original range stopped before EOF"); return }
      output.append(part); offset += Int64(part.count)
    }
    #expect(output == bytes)
  }

  @Test(arguments: ["../escape", "/tmp/escape", "nested//escape", "nested/./escape"])
  func originalFilePathsCannotLeaveTheActualOwner(_ path: String) async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    let file = NativeRPCValue.object([.init("id", .string(Self.file)), .init("kind", .string("upload")), .init("file", .string(path))])
    _ = try await f.tasks.put(Self.row(attachments: [file]), now: true)
    await #expect(throws: ArrivalReceiveFailure.unsafePath) { _ = try await f.capture() }
  }

  @Test func importCommitsFieldsCommentsAndLinksThroughTheActualWriter() async throws {
    let a = try await Fixture.make(); defer { a.remove() }
    let b = try await Fixture.make(device: Self.otherDevice); defer { b.remove() }
    _ = try await a.tasks.put(Self.row(), now: true)
    let operation = try await a.capture(), links = try await a.tasks.arrivalLinkCapture()(operation)
    let prepared = try await b.adapter.validateIncoming([operation], files: [])
    let result = try await b.owner.arrivalApply(prepared, origin: .init(deviceId: Self.device, sequence: .zero), links: links, lifetime: b.lifetime)
    #expect(result.verified)
    let actual = try await b.tasks.arrivalReadLinks(taskId: operation.entityId)
    #expect(try BackendArrivalE2Tasks.equal(actual, links))
    let row = try #require(try await b.tasks.byID("local:" + Self.task)?.value)
    #expect(row["stopped"].bool == true && row["sessionId"].isNullish)
    #expect(row["hootTurnOpen"].bool != true)
  }

  @Test func importCannotSeparateAnOriginalFromDifferentLinks() async throws {
    let a = try await Fixture.make(); defer { a.remove() }
    _ = try await a.tasks.put(Self.row(), now: true)
    let operation = try await a.capture(), prepared = try await a.adapter.validateIncoming([operation], files: [])
    let wrong = BackendArrivalRecords.TaskLinks(comments: CloudValue(.array([])), attachments: [], runHistory: [])
    await #expect(throws: CloudFailure.checksumMismatch) {
      _ = try await a.owner.arrivalApply(prepared, origin: .init(deviceId: Self.device, sequence: .zero), links: wrong, lifetime: a.lifetime)
    }
  }

  @Test func missingLinkedRunRefusesTheFieldWriteBeforeBookkeeping() async throws {
    let a = try await Fixture.make(); defer { a.remove() }
    let b = try await Fixture.make(device: Self.otherDevice); defer { b.remove() }
    _ = try await a.tasks.put(Self.row(), now: true); try await a.tasks.putAgentRun(Self.runRow())
    let op = try await a.capture(), links = try await a.tasks.arrivalLinkCapture()(op)
    let prepared = try await b.adapter.validateIncoming([op], files: [])
    await #expect(throws: (any Error).self) {
      _ = try await b.owner.arrivalApply(prepared, origin: .init(deviceId: Self.device, sequence: .zero), links: links, lifetime: b.lifetime)
    }
    #expect(try await b.tasks.byID("local:" + Self.task) == nil)
    #expect(try b.tasks.recordDeletes.saved("speaks:" + op.entityId) == nil)
  }

  @Test(arguments: ["account", "attachment"])
  func cancellationDuringAwaitRefusesTheFinalFieldCommit(_ boundary: String) async throws {
    let a = try await Fixture.make(); defer { a.remove() }
    let b = try await Fixture.make(device: Self.otherDevice); defer { b.remove() }
    _ = try await a.tasks.put(Self.row(), now: true)
    let operation = try await a.capture(), links = try await a.tasks.arrivalLinkCapture()(operation)
    let gate = Gate()
    let owner = BackendCloudKindsTasks(store: b.tasks, projects: { await gate.pause(); return [] })
    owner.configureDeleteRule(gate: { true }, macNames: { _ in "Fixture computer" }, serviceTime: { Self.now })
    let value = try await a.owner.cloudRecords()[operation.entityId]
    let job = Task {
      try await CloudArrivalWriteLifetime.$current.withValue(b.lifetime) {
        try await owner.cloudWrite(entity: operation.entityId, value: try #require(value), expecting: nil)
      }
    }
    await gate.entered()
    if boundary == "account" { b.lifetime.invalidate() }
    else { await b.tasks.arrivalDeactivate(account: b.account, lifetime: b.lifetime) }
    await gate.release()
    await #expect(throws: (any Error).self) { try await job.value }
    #expect(try await b.tasks.byID("local:" + Self.task) == nil)
    _ = links
  }

  @Test func expectedRowChangeRefusesAStaleFinalCommit() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let operation = try await f.capture(), links = try await f.tasks.arrivalLinkCapture()(operation)
    let before = try #require(try await f.tasks.byID("local:" + Self.task))
    _ = try await f.tasks.update(before.id, patch: .object([.init("title", .string("A newer local edit"))]), now: true)
    let decorated = try await f.tasks.arrivalExportRow(before.value)
    await #expect(throws: CloudFailure.versionChanged) {
      try await f.tasks.arrivalWriteFields(decorated, expecting: before.value, operation: operation, links: links,
        heads: f.tasks.recordDeletes.arrivalHeads(operation.entityId), lifetime: f.lifetime, bookkeeping: {})
    }
    #expect(try await f.tasks.byID(before.id)?.value["title"].string == "A newer local edit")
  }

  @Test(arguments: ["tasks", "seats", "agents"])
  func cloudOnlyIsRefusedAtThePendingAuthorityBoundary(_ kind: String) async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let entry = try await f.entry()
    let changed = try Self.kind(entry, kind)
    #expect(throws: BackendArrivalW8Delete.Failure.invalidAuthority) {
      try BackendArrivalB9KeeperTransactions.pending(entries: [changed], intent: Self.actor().intent(place: "", scope: .cloud))
    }
  }

  @Test func actualTaskOwnerRejectsCloudOnlyBeforeAnyEffect() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let entry = try await f.entry(), effects = Effects(tasks: f.tasks)
    await f.owner.setArrivalEffects(effects)
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidAuthority) {
      _ = try await f.owner.arrivalW8Perform(.delete([Self.item(entry)], [entry], .cloud, Self.actor()), lease: f.lease)
    }
    #expect(await effects.entries.isEmpty)
    #expect(try await f.tasks.byID("local:" + Self.task) != nil)
  }

  @Test func expectedEntryAndTheExactLeaseReachTaskEffectAndBookkeeping() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let entry = try await f.entry(), effects = Effects(tasks: f.tasks)
    _ = try await f.owner.arrivalW8Perform(.catalog([entry]), lease: f.lease)
    await f.owner.setArrivalEffects(effects)
    _ = try await f.owner.arrivalW8Perform(.delete([Self.item(entry)], [entry], .everywhere, Self.actor()), lease: f.lease)
    #expect(await effects.entries == [entry])
    #expect(await effects.account === f.lifetime)
    #expect(try await f.tasks.byID("local:" + Self.task) == nil)
    let actions = try f.tasks.recordDeletes.arrivalPending(lease: f.lease)
    #expect(actions.count == 1 && actions[0].applied)
    #expect(actions[0].expected == [entry])
    #expect(actions[0].actor?.session == "Fixture agent session")
  }

  @Test func restoreAuthorsANewOwnerRevisionAndUnionsTheFreshCatalog() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let original = try await f.entry()
    _ = try await f.owner.arrivalW8Perform(.catalog([original]), lease: f.lease)
    _ = try await f.owner.arrivalW8Perform(.delete([Self.item(original)], [original], .everywhere, Self.actor()), lease: f.lease)
    let tombstone = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: Self.actor()).entries[0]
    let unrelated = try Self.unrelated(original)
    let answer = try await f.owner.arrivalW8Perform(.restore([original], [tombstone, unrelated], Self.group), lease: f.lease)
    guard case .entries(let entries) = answer, let restored = entries.first else { Issue.record("No authored original"); return }
    #expect(restored.versionId != original.versionId && restored.removed == nil)
    let op = try BackendArrivalB9KeeperTransactions.operation(restored)
    #expect(try f.records.graph(CloudBrainRecordKey(domain: "tasks", entity: original.recordId)).nodes[op.revision] != nil)
    #expect(try f.records.graph(CloudBrainRecordKey(domain: "tasks", entity: original.recordId)).isAncestor(original.versionId, of: op.revision))
    let union = try BackendArrivalW8Delete.restoring(entries, into: [tombstone, unrelated], group: Self.group)
    #expect(union.contains(tombstone) && union.contains(unrelated) && union.contains(restored))
    try Self.assertSignedCatalog(union, generation: 7)
  }

  @Test func restoreKeepsOriginalFileBytesAndDoesNotStartPastWork() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    let file = try f.upload(Data("recoverable uploaded material".utf8))
    _ = try await f.tasks.put(Self.row(attachments: [file]), now: true)
    let original = try await f.entry()
    _ = try await f.owner.arrivalW8Perform(.catalog([original]), lease: f.lease)
    _ = try await f.owner.arrivalW8Perform(.delete([Self.item(original)], [original], .everywhere, Self.actor()), lease: f.lease)
    let removal = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: Self.actor()).entries[0]
    let answer = try await f.owner.arrivalW8Perform(.restore([original], [removal], Self.group), lease: f.lease)
    guard case .entries(let entries) = answer, let restored = entries.first else { Issue.record("Missing restored original"); return }
    let operation = try BackendArrivalB9KeeperTransactions.operation(restored)
    let bytes = try await f.tasks.arrivalReadAttachment(operation: operation, attachmentId: Self.file, offset: 0, maximumBytes: 4096)
    #expect(bytes == Data("recoverable uploaded material".utf8))
    let local = try #require(try await f.tasks.byID("local:" + Self.task))
    #expect(local.sessionID == nil && local.value["stopped"].bool == true && local.value["hootTurnOpen"].bool != true)
    let held = try f.tasks.recordDeletes.arrivalWithState(lease: f.lease) { _, keeper in
      try keeper.arrivalRetained(action: "restore-original:" + Self.group, itemKey: original.recordId, kind: "task")
    }
    #expect(held == (try CloudArrivalWire.encode(original)))
  }

  @Test func restorationReplayReusesTheSameAuthoredRevision() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let original = try await f.entry()
    _ = try await f.owner.arrivalW8Perform(.catalog([original]), lease: f.lease)
    _ = try await f.owner.arrivalW8Perform(.delete([Self.item(original)], [original], .everywhere, Self.actor()), lease: f.lease)
    let removed = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: Self.actor()).entries
    let first = try await f.owner.arrivalW8Perform(.restore([original], removed, Self.group), lease: f.lease)
    let second = try await f.owner.arrivalW8Perform(.restore([original], removed, Self.group), lease: f.lease)
    guard case .entries(let a) = first, case .entries(let b) = second else { Issue.record("No durable restore result"); return }
    #expect(a == b)
  }

  @Test func interveningLiveCatalogWorkPreventsRestoration() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let original = try await f.entry()
    await #expect(throws: CloudFailure.versionChanged) {
      _ = try await f.owner.arrivalW8Perform(.restore([original], [original], Self.group), lease: f.lease)
    }
    #expect(try await f.tasks.byID("local:" + Self.task)?.value["title"].string == "Retained fixture task")
  }

  @Test func publicRestoreCannotBypassTheManualW8Context() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let original = try await f.entry()
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) { _ = try await f.tasks.arrivalRestore(original, lease: f.lease) }
  }

  @Test func exactVerifiedTaskRemovalContextIsDurableBeforeEffects() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let entry = try await f.entry(), effects = Effects(tasks: f.tasks)
    _ = try await f.owner.arrivalW8Perform(.catalog([entry]), lease: f.lease)
    await f.owner.setArrivalEffects(effects)
    let publication = try BackendArrivalW8Delete.publication([entry], scope: .everywhere, actor: Self.actor())
    let removed = publication.entries[0]
    _ = try await f.owner.arrivalW8Perform(.removeVerified(removed, BackendArrivalW8Delete.intent(removed), .init(9), Self.now + 17), lease: f.lease)
    #expect(await effects.context?.0 == (try ArrivalCounter(9)))
    #expect(await effects.context?.1 == Self.now + 17)
    let durable = try await f.tasks.arrivalVerifiedRemovalContext(removed, lease: f.lease)
    #expect(durable.generation.value == 9 && durable.committedAt == Self.now + 17)
    #expect(try await f.tasks.byID("local:" + Self.task) == nil)
  }

  @Test func wrongAcceptanceContextCannotRemoveARecordedRun() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    try await f.tasks.putAgentRun(Self.runRow())
    let original = try #require(try await f.tasks.arrivalHistoryInventory(keyEpoch: 1, authority: f.authority).entries.first)
    let removed = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: Self.actor()).entries[0]
    let intent = try BackendArrivalW8Delete.intent(removed)
    try f.tasks.recordDeletes.arrivalKeepReceiveContext(removed, generation: .init(2), committedAt: Self.now, lease: f.lease)
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) {
      try await f.tasks.arrivalHistoryReceiveRemoval(removed, intent: intent, generation: .init(3), committedAt: Self.now, lease: f.lease)
    }
    #expect(try await f.tasks.agentRun(Self.run) != nil)
  }

  @Test func verifiedRunRemovalUsesAcceptanceTimeAndSurvivesAReopen() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    try await f.tasks.putAgentRun(Self.runRow())
    let original = try #require(try await f.tasks.arrivalHistoryInventory(keyEpoch: 1, authority: f.authority).entries.first)
    let removed = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: Self.actor()).entries[0]
    _ = try await f.owner.arrivalW8Perform(.removeVerified(removed, BackendArrivalW8Delete.intent(removed), .init(2), Self.now + 111), lease: f.lease)
    #expect(try await f.tasks.agentRun(Self.run) == nil)
    #expect(try await f.tasks.arrivalHistoryInventory(keyEpoch: 1, authority: f.authority).entries.isEmpty)
    let state = try f.tasks.recordDeletes.arrivalWithState(lease: f.lease) { state, _ in
      try state.arrivalDeadline(entity: removed.recordId, group: Self.group)
    }
    #expect(state == Self.now + 111 + 2_592_000_000)
    let fresh = BackendTaskStore(persistence: f.persistence)
    try await fresh.start()
    #expect(try await fresh.agentRun(Self.run) == nil)
    let answer = try await f.owner.arrivalW8Perform(.restore([original], [removed], Self.group), lease: f.lease)
    guard case .entries(let restored) = answer, let authored = restored.first else { Issue.record("Missing run restoration"); return }
    #expect(authored.versionId != original.versionId && authored.parents.contains(removed.versionId))
    #expect(CloudBrainRecordAdapter.equal(try await f.tasks.agentRun(Self.run), ArrivalBrowserHistoryRecords.inert(Self.runRow())))
    #expect(try await f.tasks.arrivalHistoryInventory(keyEpoch: 1, authority: f.authority).entries.contains(authored))
  }

  @Test func runRemovalRefusesAChangedLocalRunRatherThanErasingIt() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    try await f.tasks.putAgentRun(Self.runRow())
    let original = try #require(try await f.tasks.arrivalHistoryInventory(keyEpoch: 1, authority: f.authority).entries.first)
    try await f.tasks.putAgentRun(Self.runRow().setting("summary", .string("a newer result")))
    let removed = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: Self.actor()).entries[0]
    await #expect(throws: CloudFailure.versionChanged) {
      _ = try await f.owner.arrivalW8Perform(.removeVerified(removed, BackendArrivalW8Delete.intent(removed), .init(2), Self.now), lease: f.lease)
    }
    #expect(try await f.tasks.agentRun(Self.run)?["summary"].string == "a newer result")
  }

  @Test func shorterRunInventoryDoesNotInventDeleteIntent() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    try await f.tasks.putAgentRun(Self.runRow())
    _ = try await f.tasks.arrivalHistoryInventory(keyEpoch: 1, authority: f.authority)
    #expect(try f.tasks.recordDeletes.arrivalPending(lease: f.lease).isEmpty)
    #expect(try f.tasks.recordDeletes.arrivalWithState(lease: f.lease) { state, _ in try state.intent(at: Self.run) } == nil)
  }

  @Test func liveTaskReadbackCannotReadATrashRow() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let entry = try await f.entry()
    _ = try await f.owner.arrivalW8Perform(.catalog([entry]), lease: f.lease)
    _ = try await f.owner.arrivalW8Perform(.delete([Self.item(entry)], [entry], .everywhere, Self.actor()), lease: f.lease)
    await #expect(throws: CloudFailure.versionChanged) { _ = try await f.tasks.arrivalReadLinks(taskId: entry.recordId) }
  }

  @Test func binDenialPrecedesEveryOwnerAndHistoryRead() async throws {
    let calls = Calls()
    let coordinator = BackendArrivalW8Delete(deviceId: Self.device, lifetime: CloudArrivalWriteLifetime(), ports: .init(
      check: {}, syncEnabled: { _ in true }, mark: { _, _ in await calls.hit(); return nil }, target: { _ in await calls.hit(); return nil },
      owners: { await calls.hit(); return [:] }, manuals: { await calls.hit(); return [] },
      history: { _, _ in await calls.hit(); throw CloudFailure.unavailable },
      publish: { _, _ in await calls.hit(); throw CloudFailure.unavailable }, sourceChanged: { _ in }, macName: { _ in "Fixture computer" }))
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await coordinator.contents(allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await coordinator.retainedGroups(projectId: nil, allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await coordinator.putBack(Self.group, projectId: nil, allowBin: false) }
    #expect(await calls.count == 0)
  }

  @Test func crashBeforeRecordCommitReusesTheDurableRestoreIntent() async throws {
    let fault = Fault()
    let f = try await Fixture.make(fault: { try fault.check($0) }); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let original = try await f.entry()
    _ = try await f.owner.arrivalW8Perform(.catalog([original]), lease: f.lease)
    _ = try await f.owner.arrivalW8Perform(.delete([Self.item(original)], [original], .everywhere, Self.actor()), lease: f.lease)
    let removal = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: Self.actor()).entries
    fault.set(true)
    await #expect(throws: FixtureFailure.interrupted) {
      _ = try await f.owner.arrivalW8Perform(.restore([original], removal, Self.group), lease: f.lease)
    }
    let key = "arrival-restore:" + f.account.subjectHash + ":" + original.recordId + ":" + Self.group
    let intent = try #require(try f.tasks.recordDeletes.saved(key))
    let revision = try #require(intent["entry"]["versionId"].string)
    #expect(intent["entry"]["removed"].isNullish)
    #expect(try await f.tasks.byID("local:" + Self.task) == nil)
    fault.set(false)
    let answer = try await f.owner.arrivalW8Perform(.restore([original], removal, Self.group), lease: f.lease)
    guard case .entries(let entries) = answer else { Issue.record("No replayed original"); return }
    #expect(entries.first?.versionId == revision)
    #expect(try await f.tasks.byID("local:" + Self.task) != nil)
  }

  @Test func wrongReceiptCannotAcknowledgeAnotherTaskAction() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let original = try await f.entry()
    _ = try await f.owner.arrivalW8Perform(.catalog([original]), lease: f.lease)
    _ = try await f.owner.arrivalW8Perform(.delete([Self.item(original)], [original], .everywhere, Self.actor()), lease: f.lease)
    let action = try #require(f.tasks.recordDeletes.arrivalPending(lease: f.lease).first)
    let otherActor = CloudDeleteActor(by: .ai, mac: Self.device, macName: "Fixture computer", session: "Another session",
      agent: "Fixture agent", at: Self.now, group: UUID().uuidString.lowercased())
    let other = try BackendArrivalB9KeeperTransactions.pending(entries: [original], intent: otherActor.intent(place: "", scope: .everywhere))
    let summary = try CloudArrivalCompatibility.inventory(action.pending.entries)
    let receipt = ArrivalIndexPublished(requestId: UUID().uuidString.lowercased(), generation: try .init(2), parentGeneration: try .init(1),
      descriptorHash: summary.root, inventory: .init(complete: true, items: summary.count, bytes: summary.bytes,
        root: summary.root, kinds: [.init(kind: "tasks", items: summary.count, bytes: summary.bytes, root: summary.root)]),
      sequence: try .init(2), committedAt: Self.now)
    await #expect(throws: BackendArrivalW8Delete.Failure.changed) {
      _ = try await f.owner.arrivalW8Perform(.recordPublication(other, receipt), lease: f.lease)
    }
    #expect(try f.tasks.recordDeletes.arrivalPending(lease: f.lease).first?.pending.publicationReceipt == nil)
  }

  @Test func newerOriginalRejectsTheExpectedOlderDelete() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    _ = try await f.tasks.put(Self.row(), now: true)
    let old = try await f.entry()
    _ = try await f.owner.arrivalW8Perform(.catalog([old]), lease: f.lease)
    _ = try await f.tasks.update("local:" + Self.task, patch: .object([.init("title", .string("new head"))]), now: true)
    _ = try await f.capture()
    await #expect(throws: CloudFailure.versionChanged) {
      _ = try await f.owner.arrivalW8Perform(.delete([Self.item(old)], [old], .everywhere, Self.actor()), lease: f.lease)
    }
    #expect(try await f.tasks.byID("local:" + Self.task)?.value["title"].string == "new head")
    #expect(try f.tasks.recordDeletes.arrivalPending(lease: f.lease).isEmpty)
  }

  @Test(arguments: ["crm-task:", "task-system:", "task-link:"])
  func unsupportedTransitiveWritersRefuseBeforeTheirOwners(_ prefix: String) async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    await #expect(throws: ArrivalReceiveFailure.unsupportedPlacement) {
      try await CloudArrivalWriteLifetime.$current.withValue(f.lifetime) {
        try await f.owner.cloudWrite(entity: prefix + "fixture", value: .object([]), expecting: nil)
      }
    }
    #expect(try await f.tasks.all(includeTrash: true).isEmpty)
  }

  @Test func linkedRunMetadataSurvivesTheRealHistoryPlacementAndReadback() async throws {
    let f = try await Fixture.make(); defer { f.remove() }
    let file = f.root.appendingPathComponent("verified-history-file")
    let bytes = Data("retained linked run file".utf8)
    try bytes.write(to: file)
    let record = BackendArrivalHistory.Record(category: .taskRun, id: Self.run,
      value: CloudValue(Self.runRow()), files: [Self.file])
    let entry = try BackendArrivalHistory.entry(record, revision: .init(id: UUID().uuidString.lowercased(), parents: [],
      deviceId: Self.otherDevice, modifiedAt: Self.now, keyEpoch: 1))
    let history = BackendArrivalHistory(ports: .init(inventory: { throw CloudFailure.unavailable }, authorize: {},
      disposition: { _ in .required }, isPublished: { _ in true }, filesVerified: { expected in
        guard expected.files == [Self.file] else { return false }
        return try Data(contentsOf: file) == bytes
      }, mergeRetaining: { try await f.tasks.arrivalHistoryMerge($0, authority: f.authority) },
      verify: { try await f.tasks.arrivalHistoryVerify($0, authority: f.authority) }, removal: { _ in throw CloudFailure.unavailable }))
    _ = try await history.place(entry)
    #expect(try await history.verify(entry))
    let inventory = try await f.tasks.arrivalHistoryInventory(keyEpoch: 1, authority: f.authority)
    let retained = try #require(inventory.entries.first { $0.versionId == entry.versionId })
    #expect(try BackendArrivalHistory.record(retained).files == [Self.file])
    try Data("a corrupted local delivery".utf8).write(to: file)
    #expect(try await history.verify(entry) == false)
  }

  private static func row(attachments: [NativeRPCValue] = []) -> NativeRPCValue {
    .object([.init("id", .string("local:" + task)), .init("keyId", .string("local")), .init("externalTaskId", .string(task)),
      .init("local", .bool(true)), .init("title", .string("Retained fixture task")), .init("process", .string("stopped")),
      .init("stopped", .bool(true)), .init("sessionId", .null), .init("project", .string("")),
      .init("assignee", .object([.init("kind", .string("none"))])), .init("notes", .array([])),
      .init("detail", .object([.init("attachments", .array(attachments)), .init("comments", .array([
        .object([.init("id", .string("comment-posted")), .init("text", .string("A posted comment"))]),
        .object([.init("id", .string("comment-draft")), .init("text", .string("A scheduled comment"))])])),
        .init("commentMeta", .object([.init("comment-draft", .object([.init("scheduledFor", .number(Double(now + 90_000)))]))])),
        .init("reminders", .array([.string("local reminder")])), .init("recurrenceRule", .string("device-owned"))]))])
  }

  private static func runRow() -> NativeRPCValue {
    .object([.init("id", .string(run)), .init("task_id", .string("local:" + task)), .init("agent_id", .string("fixture-agent")),
      .init("session_id", .string("fixture-session")), .init("started_at", .number(Double(now - 100))),
      .init("ended_at", .number(Double(now))), .init("outcome", .string("completed"))])
  }

  private static func actor() -> CloudDeleteActor {
    .init(by: .ai, mac: device, macName: "Fixture computer", session: "Fixture agent session", agent: "Fixture agent", at: now - 1, group: group)
  }
  private static func item(_ entry: ArrivalEntry) -> CloudDeleteItem { .init(id: entry.recordId, kind: "task", name: "Fixture task") }
  private static func source(_ f: Fixture, capture: @escaping @Sendable (CloudOperation) throws -> BackendArrivalRecords.TaskLinks) throws -> BackendArrivalRecords.Source {
    try BackendArrivalRecords.tasks(adapter: f.adapter, keyEpoch: 1, links: capture, place: { _, _ in throw CloudFailure.unavailable })
  }
  private static func replacing(_ op: CloudOperation, payload: CloudValue) -> CloudOperation {
    .init(v: op.v, opId: op.opId, originDevice: op.originDevice, domain: op.domain, entityId: op.entityId,
      revision: op.revision, parents: op.parents, kind: op.kind, source: op.source, createdAt: op.createdAt, payload: payload, payloadHash: op.payloadHash)
  }
  private static func kind(_ entry: ArrivalEntry, _ kind: String) throws -> ArrivalEntry {
    try .init(kind: kind, recordId: entry.recordId, projectId: entry.projectId, rootId: entry.rootId,
      versionId: entry.versionId, parents: entry.parents, originDeviceId: entry.originDeviceId, modifiedAt: entry.modifiedAt,
      storageClass: entry.storageClass, keyEpoch: entry.keyEpoch, platforms: entry.platforms, payloadType: entry.payloadType,
      payload: entry.payload, rawBytes: entry.rawBytes, rawSha256: entry.rawSha256, slices: entry.slices)
  }
  private static func unrelated(_ entry: ArrivalEntry) throws -> ArrivalEntry {
    try .init(kind: "tasks", recordId: "task:local:unrelated", projectId: nil, rootId: nil, versionId: UUID().uuidString.lowercased(), parents: [],
      originDeviceId: device, modifiedAt: now, storageClass: .brain, keyEpoch: 1, platforms: [.macos],
      payloadType: "td-arrival-owned-record-1", payload: entry.payload, rawBytes: entry.rawBytes, rawSha256: entry.rawSha256, slices: [])
  }
  private static func assertSignedCatalog(_ entries: [ArrivalEntry], generation: Int64) throws {
    let summary = try CloudArrivalCompatibility.inventory(entries)
    let inventory = ArrivalInventory(complete: true, items: summary.count, bytes: summary.bytes, root: summary.root,
      kinds: [.init(kind: "tasks", items: summary.count, bytes: summary.bytes, root: summary.root)])
    let draft = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
      parentGeneration: try .init(generation), descriptorHash: CloudSyncBytes.hash(try CloudArrivalWire.encode(entries)),
      indexBundleIds: [UUID().uuidString.lowercased()], inventory: inventory, signature: String(repeating: "A", count: 86))
    let message = try CloudArrivalWire.indexSignatureMessage(subject: Self.device, request: draft)
    let signer = P256.Signing.PrivateKey(), signature = try signer.signature(for: message)
    #expect(signer.publicKey.isValidSignature(signature, for: message))
    #expect(!signer.publicKey.isValidSignature(signature, for: Data("different fresh head".utf8)))
  }

  private struct Fixture: Sendable {
    let root: URL
    let remote: URL
    let persistence: BackendTaskPersistence
    let account: CloudBrainAgentsAccount
    let records: CloudBrainAgentsStore
    let origins: CloudBrainRecordOrigins
    let tasks: BackendTaskStore
    let owner: BackendCloudKindsTasks
    let adapter: CloudBrainRecordAdapter
    let lifetime: CloudArrivalWriteLifetime
    let authority: BackendArrivalW5Browser.Authority
    var lease: BackendArrivalW8Delete.Lease { authority.keeperLease }

    static func make(device: String = ArrivalG36Tests.device, active: Bool = true,
      fault: (@Sendable (String) throws -> Void)? = nil) async throws -> Self {
      let root = Bundle(for: ArrivalB10CompositionTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ArrivalG36-" + UUID().uuidString, isDirectory: true)
      let remote = root.appendingPathComponent("remote", isDirectory: true)
      try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
      let persistence = try BackendTaskPersistence(directory: remote, ownership: .exclusive)
      let account = try CloudBrainAgentsAccount(subjectHash: String(repeating: "a", count: 64), deviceID: device)
      let records = try CloudBrainAgentsStore(directory: account.directory(owner: root, namespace: "records"), account: account,
        clock: .init(read: { ArrivalG36Tests.now }), fault: fault)
      let origins = try CloudBrainRecordOrigins(cloudFolder: root.appendingPathComponent("cloud"), account: account.subjectHash)
      let tasks = BackendTaskStore(persistence: persistence)
      try await tasks.start()
      let owner = BackendCloudKindsTasks(store: tasks, projects: { [] })
      owner.configureDeleteRule(gate: { true }, macNames: { _ in "Fixture computer" }, serviceTime: { ArrivalG36Tests.now })
      let adapter = try owner.adapter(store: records, account: account, origins: origins)
      let lifetime = CloudArrivalWriteLifetime(), authority = BackendArrivalW5Browser.Authority(lifetime: lifetime, current: {})
      if active { try await tasks.arrivalActivate(account: account, keyEpoch: 1, lifetime: lifetime, enabled: { true }) }
      return .init(root: root, remote: remote, persistence: persistence, account: account, records: records,
        origins: origins, tasks: tasks, owner: owner, adapter: adapter, lifetime: lifetime, authority: authority)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func upload(_ bytes: Data) throws -> NativeRPCValue {
      let directory = remote.appendingPathComponent(ArrivalG36Tests.task)
      let file = ArrivalG36Tests.file + "-fixture.dat"
      let storage = try BackendTaskPersistence(directory: directory, ownership: .exclusive)
      try storage.writeBytes(file, data: bytes, replace: false)
      return .object([.init("id", .string(ArrivalG36Tests.file)), .init("kind", .string("upload")), .init("fileName", .string("fixture.dat")),
        .init("file", .string(ArrivalG36Tests.task + "/" + file)), .init("sizeBytes", .number(Double(bytes.count)))])
    }
    func capture() async throws -> CloudOperation {
      _ = try await owner.cloudRecords()
      _ = try await adapter.captureLocal()
      let revisions = try records.ownUnhanded(domain: "tasks", limit: 128)
      let revision = try #require(revisions.last { $0.key.entity == "task:local:" + ArrivalG36Tests.task }).revision
      let payload = CloudValue(revision.version.payload())
      return .init(v: 1, opId: revision.opId, originDevice: revision.node.device, domain: "tasks",
        entityId: "task:local:" + ArrivalG36Tests.task, revision: revision.opId, parents: revision.parents, kind: .put,
        source: .init(sourceId: BackendCloudKindsTasks.sourceID, recordId: "task:local:" + ArrivalG36Tests.task), createdAt: revision.time,
        payload: payload, payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(payload)))
    }
    func entry() async throws -> ArrivalEntry {
      let operation = try await capture(), capture = try await tasks.arrivalLinkCapture()
      return try ArrivalG36Tests.source(self, capture: capture).entry(operation)
    }
  }

  private enum FixtureFailure: Error { case interrupted }
  private final class Fault: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    func set(_ value: Bool) { lock.withLock { armed = value } }
    func check(_ point: String) throws {
      if lock.withLock({ armed }), point == "receive.others" { throw FixtureFailure.interrupted }
    }
  }
  private actor Gate {
    private var started = false
    private var observer: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    func pause() async { started = true; observer?.resume(); observer = nil; await withCheckedContinuation { waiter = $0 } }
    func entered() async { if !started { await withCheckedContinuation { observer = $0 } } }
    func release() { waiter?.resume(); waiter = nil }
  }
  private actor Calls { var count = 0; func hit() { count += 1 } }
  private actor Effects: BackendArrivalTaskEffects {
    let tasks: BackendTaskStore
    var entries: [ArrivalEntry] = []
    var account: CloudArrivalWriteLifetime?
    var context: (ArrivalCounter, Int64)?
    init(tasks: BackendTaskStore) { self.tasks = tasks }
    func arrivalRemove(_ entry: ArrivalEntry, actor: CloudDeleteActor, lease: BackendArrivalW8Delete.Lease) async throws {
      entries.append(entry); account = lease.account
      let row = try await tasks.byID("local:" + ArrivalG36Tests.task)
      if entry.removed != nil {
        let received = try await tasks.arrivalVerifiedRemovalContext(entry, lease: lease)
        context = (received.generation, received.committedAt)
        try await tasks.arrivalCommitVerifiedTaskRemoval(entry, actor: actor, generation: received.generation,
          committedAt: received.committedAt, lease: lease, comparing: row)
      } else {
        try await tasks.arrivalCommitTaskRemoval(entry, actor: actor, lease: lease, comparing: try #require(row))
      }
    }
  }
}
