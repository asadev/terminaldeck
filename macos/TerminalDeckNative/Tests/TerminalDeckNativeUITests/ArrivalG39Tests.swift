import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// New write-only checks. The range and receipt ports below are fixture-only; production G38
/// obtains G37 from the retained task store and G05 from the account Engine, never these ports.
final class ArrivalG39Tests: XCTestCase, @unchecked Sendable {
  private typealias Links = BackendArrivalRecords.TaskLinks
  private typealias Supplier = BackendArrivalTaskLinks
  private let device = "10000000-0000-4000-8000-000000000001"

  func testCaptureKeepsExactOriginalCommentsAttachmentsAndRunLinksAfterRowChanges() async throws {
    let fixture = try await fixture()
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    await fixture.owner.replace(links(comments: "newer", attachments: ["new-file"], runs: ["new-run"]))
    let captured = try supplier.original(fixture.operation)
    XCTAssertTrue(try BackendArrivalE2Tasks.equal(captured, fixture.links))
    XCTAssertEqual(captured.comments.raw.elements?.first?["unknown"].string, "retained")
    XCTAssertEqual(captured.attachments, ["attachment-original"])
    XCTAssertEqual(captured.runHistory, ["run-original"])
    let count = await fixture.owner.readbacks
    XCTAssertEqual(count, 0, "Capture must never read today's row")
  }

  func testCaptureRefusesUnknownOriginalEvenWhenVisibleTaskExists() async throws {
    let fixture = try await fixture()
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    let unknown = try operation(id: UUID().uuidString.lowercased())
    XCTAssertThrowsError(try supplier.original(unknown))
  }

  func testCaptureRefusesChangedPayloadUnderOriginalIdentity() async throws {
    let fixture = try await fixture()
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    let changed = try operation(id: fixture.operation.opId, payload: .object([.init("changed", .bool(true))]))
    XCTAssertThrowsError(try supplier.original(changed))
  }

  func testCaptureRefusesPayloadHashMismatchBeforeOwnerCapture() async throws {
    let fixture = try await fixture()
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    let original = fixture.operation
    let broken = CloudOperation(v: original.v, opId: original.opId, originDevice: original.originDevice,
      domain: original.domain, entityId: original.entityId, revision: original.revision,
      parents: original.parents, kind: original.kind, source: original.source, createdAt: original.createdAt,
      payload: original.payload, payloadHash: String(repeating: "0", count: 64))
    XCTAssertThrowsError(try supplier.original(broken))
  }

  func testReadyRequiresBothActualFileAndRunArchiveReceipts() async throws {
    let fixture = try await fixture()
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    let ready = try await supplier.ready(fixture.entity, fixture.links)
    XCTAssertTrue(ready)
    let references = await fixture.materials.requested
    XCTAssertEqual(references.map(\.kind), [.attachment, .runHistory])
    XCTAssertEqual(references.map(\.id), fixture.links.attachments + fixture.links.runHistory)
    let statistics = await fixture.cache.statistics()
    XCTAssertEqual(statistics.pins, 2)
    XCTAssertGreaterThan(statistics.bytesRead, 0)
  }

  func testReadbackReopensMaterialRatherThanReusingReadyEvidence() async throws {
    let fixture = try await fixture()
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    _ = try await supplier.ready(fixture.entity, fixture.links)
    try FileManager.default.removeItem(at: fixture.files[0])
    let error = await failure { _ = try await supplier.readback(fixture.entity) }
    XCTAssertNotNil(error)
    let requests = await fixture.materials.requested
    XCTAssertEqual(requests.count, 3, "Readback must attempt a fresh owner open after readiness")
  }

  func testVerifyComparesIndependentCutsAndReadbacks() async throws {
    let fixture = try await fixture()
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    let verified = try await supplier.verify(fixture.entity, fixture.links)
    XCTAssertTrue(verified)
    let opens = await fixture.materials.requested.count
    let reads = await fixture.owner.readbacks
    XCTAssertEqual(opens, 4)
    XCTAssertEqual(reads, 2)
  }

  func testValidReplacementWithSameLinkIdCannotMasqueradeAsSameOriginal() async throws {
    let fixture = try await fixture(attachmentsOnly: true)
    defer { fixture.remove() }
    await fixture.materials.setMode(.replaceOriginalOnSecondOpen)
    let supplier = try await fixture.supplier()
    let error = await failure { _ = try await supplier.verify(fixture.entity, fixture.links) }
    XCTAssertEqual(error as? ArrivalReceiveFailure, .ownerVerification)
  }

  func testChangedCommentsFailVerificationWithoutChangingTask() async throws {
    let fixture = try await fixture()
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    await fixture.owner.replace(links(comments: "another-comment", attachments: fixture.links.attachments,
      runs: fixture.links.runHistory))
    let verified = try await supplier.verify(fixture.entity, fixture.links)
    XCTAssertFalse(verified)
    let opens = await fixture.materials.requested.count
    XCTAssertEqual(opens, 2)
  }

  func testTrueZeroLinksStillRequiresActiveOwnerAndIndependentCommentReadback() async throws {
    let fixture = try await fixture(empty: true)
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    let verified = try await supplier.verify(fixture.entity, fixture.links)
    XCTAssertTrue(verified)
    let requests = await fixture.materials.requested
    let readbacks = await fixture.owner.readbacks
    XCTAssertTrue(requests.isEmpty)
    XCTAssertEqual(readbacks, 2)
    fixture.attachment.invalidate()
    _ = await failure { _ = try await supplier.verify(fixture.entity, fixture.links) }
  }

  func testUnavailableDeliveryGateRefusesBeforeCaptureOrMaterialRead() async throws {
    let fixture = try await fixture(empty: true)
    defer { fixture.remove() }
    let error = await failure {
      _ = try await Supplier.assemble(owner: fixture.ownerPort, content: fixture.content,
        delivery: .init(lease: fixture.lease, check: { throw CloudFailure.unavailable },
          reopen: { _, _ in throw CloudFailure.unavailable }), lifetime: fixture.account)
    }
    XCTAssertEqual(error as? CloudFailure, .unavailable)
    let captures = await fixture.owner.captures
    let pins = await fixture.cache.statistics().pins
    XCTAssertEqual(captures, 0)
    XCTAssertEqual(pins, 0)
  }

  func testFailedRowOwnerCannotClaimVerifiedZeroLinks() async throws {
    let fixture = try await fixture(empty: true)
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    await fixture.owner.failReads()
    let error = await failure { _ = try await supplier.verify(fixture.entity, fixture.links) }
    XCTAssertEqual(error as? CloudFailure, .unavailable)
  }

  func testMissingReceiptIsUnavailableRatherThanEmptyLinks() async throws {
    let fixture = try await fixture()
    defer { fixture.remove() }
    await fixture.materials.setMode(.missingReceipt)
    let supplier = try await fixture.supplier()
    let error = await failure { _ = try await supplier.ready(fixture.entity, fixture.links) }
    XCTAssertEqual(error as? CloudFailure, .unavailable)
    let captured = try supplier.original(fixture.operation)
    XCTAssertEqual(captured.attachments.count + captured.runHistory.count, 2)
  }

  func testWrongTaskReferenceOriginalRecordVersionAndDigestAreRefusedBeforePinning() async throws {
    // Six separately expanded authority/identity cases; wrongOriginal supplies a valid receipt
    // for a different original, while wrongRecordReceipt mismatches the correct original.
    for mode in [MaterialProbe.Mode.wrongTask, .wrongReference, .wrongOriginal,
      .wrongRecordReceipt, .wrongVersionReceipt, .wrongHashReceipt] {
      let fixture = try await fixture(attachmentsOnly: true)
      defer { fixture.remove() }
      await fixture.materials.setMode(mode)
      let supplier = try await fixture.supplier()
      let error = await failure { _ = try await supplier.ready(fixture.entity, fixture.links) }
      XCTAssertEqual(error as? ArrivalReceiveFailure, .ownerVerification)
      let pins = await fixture.cache.statistics().pins
      XCTAssertEqual(pins, 0)
    }
  }

  func testDifferentAccountDeliveryLeaseRefusesBeforeOwnerIO() async throws {
    let fixture = try await fixture()
    defer { fixture.remove() }
    let error = await failure {
      _ = try await Supplier.assemble(owner: fixture.ownerPort, content: fixture.content,
        delivery: fixture.delivery, lifetime: CloudArrivalWriteLifetime())
    }
    XCTAssertEqual(error as? CloudFailure, .unsafeConfiguration)
    let captures = await fixture.owner.captures
    XCTAssertEqual(captures, 0)
  }

  func testUnactivatedRealTaskOwnerCannotSupplyEmptyDeliveryCapability() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = BackendTaskStore(persistence: try .init(directory: root, ownership: .exclusive))
    let error = await failure { _ = try await Supplier.resolveDelivery(owner: store, lifetime: .init()) }
    XCTAssertEqual(error as? CloudFailure, .unavailable)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty,
      "An unactivated supplier neither opens another store nor fabricates a complete empty cut")
  }

  func testWrongPinnedClassEpochLengthAndHashCannotBeAccepted() async throws {
    // Four separately expanded G05 handoff identity cases.
    for fault in 0..<4 {
      let fixture = try await fixture(attachmentsOnly: true)
      defer { fixture.remove() }
      let originalContent = fixture.content
      let corrupted = Supplier.Content(retain: { entry, read in
        let pin = try await originalContent.retain(entry, read)
        return .init(sourceId: pin.sourceId, originalId: pin.originalId,
          rawBytes: fault == 2 ? pin.rawBytes + 1 : pin.rawBytes,
          rawSha256: fault == 3 ? String(repeating: "0", count: 64) : pin.rawSha256,
          storageClass: fault == 0 ? .secrets : pin.storageClass,
          keyEpoch: fault == 1 ? pin.keyEpoch + 1 : pin.keyEpoch)
      }, read: originalContent.read)
      let supplier = try await Supplier.assemble(owner: fixture.ownerPort, content: corrupted,
        delivery: fixture.delivery, lifetime: fixture.account)
      let error = await failure { _ = try await supplier.ready(fixture.entity, fixture.links) }
      XCTAssertEqual(error as? ArrivalReceiveFailure, .ownerVerification)
    }
  }

  func testIndependentPinnedReadDetectsCorruptionDespiteMatchingReceiptAndDescriptor() async throws {
    let fixture = try await fixture(attachmentsOnly: true)
    defer { fixture.remove() }
    await fixture.cache.setReadFault(.corrupt)
    let supplier = try await fixture.supplier()
    let error = await failure { _ = try await supplier.ready(fixture.entity, fixture.links) }
    XCTAssertEqual(error as? CloudFailure, .checksumMismatch)
  }

  func testIndependentPinnedReadDetectsTruncationGrowthAndOversizedRanges() async throws {
    // Three expanded bounded-reader failures; this is not a process-crash proof.
    for fault in [RangeCache.ReadFault.truncated, .extraTail, .oversized] {
      let fixture = try await fixture(attachmentsOnly: true)
      defer { fixture.remove() }
      await fixture.cache.setReadFault(fault)
      let supplier = try await fixture.supplier()
      let error = await failure { _ = try await supplier.ready(fixture.entity, fixture.links) }
      XCTAssertEqual(error as? CloudFailure, .checksumMismatch)
    }
  }

  func testLinkedFileLargerThanWorkingBufferUsesBoundedRanges() async throws {
    let fixture = try await fixture(attachmentsOnly: true, bytes: 3 * 64 * 1024 + 17)
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    let verified = try await supplier.verify(fixture.entity, fixture.links)
    XCTAssertTrue(verified)
    let statistics = await fixture.cache.statistics()
    XCTAssertLessThanOrEqual(statistics.maximumRead, 64 * 1024)
    XCTAssertEqual(statistics.bytesRead, 2 * (3 * 64 * 1024 + 17))
  }

  func testZeroByteLinkedFileRequiresReceiptAndReopenedEmptyDigest() async throws {
    let fixture = try await fixture(attachmentsOnly: true, bytes: 0)
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    let verified = try await supplier.verify(fixture.entity, fixture.links)
    XCTAssertTrue(verified)
    let statistics = await fixture.cache.statistics()
    XCTAssertEqual(statistics.pins, 2)
    XCTAssertEqual(statistics.reads, 2, "Each independent cut still opens and checks EOF")
  }

  func testAccountAndAttachmentRevocationAfterLastByteRefuseFinalEvidence() async throws {
    // Two expanded final-boundary cancellation cases.
    for attachment in [false, true] {
      let fixture = try await fixture(attachmentsOnly: true)
      defer { fixture.remove() }
      let revoked = attachment ? fixture.attachment : fixture.account
      await fixture.cache.setAtEOF { revoked.invalidate() }
      let supplier = try await fixture.supplier()
      let error = await failure { _ = try await supplier.ready(fixture.entity, fixture.links) }
      XCTAssertTrue(error is CancellationError)
    }
  }

  func testFinalGrantRecheckRefusesEvidenceAfterBytesWereRead() async throws {
    let fixture = try await fixture(attachmentsOnly: true)
    defer { fixture.remove() }
    let grant = CloudArrivalWriteLifetime()
    let lease = BackendArrivalW8Delete.Lease(account: fixture.account, attachment: fixture.attachment,
      allowed: { _ in try grant.check(); return true })
    let supplier = try await Supplier.assemble(owner: fixture.ownerPort, content: fixture.content,
      delivery: .init(lease: lease, check: fixture.delivery.check, reopen: fixture.delivery.reopen),
      lifetime: fixture.account)
    await fixture.cache.setAtEOF { grant.invalidate() }
    let error = await failure { _ = try await supplier.ready(fixture.entity, fixture.links) }
    XCTAssertTrue(error is CancellationError)
    let statistics = await fixture.cache.statistics()
    XCTAssertGreaterThan(statistics.bytesRead, 0)
  }

  func testCancellationBeforeOriginalCaptureDoesNotReturnHeldLinks() async throws {
    let fixture = try await fixture()
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    fixture.attachment.invalidate()
    XCTAssertThrowsError(try supplier.original(fixture.operation))
  }

  func testRemovedMaterialRefusesBeforeRangeOrPinAccess() async throws {
    let fixture = try await fixture(attachmentsOnly: true)
    defer { fixture.remove() }
    await fixture.materials.setMode(.removed)
    let supplier = try await fixture.supplier()
    let error = await failure { _ = try await supplier.ready(fixture.entity, fixture.links) }
    XCTAssertEqual(error as? ArrivalReceiveFailure, .ownerVerification)
    let statistics = await fixture.cache.statistics()
    XCTAssertEqual(statistics.pins, 0)
    XCTAssertEqual(statistics.bytesRead, 0)
  }

  func testConcurrentVerificationDoesNotShareLastReadyCut() async throws {
    let fixture = try await fixture(attachmentsOnly: true)
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    async let first = supplier.verify(fixture.entity, fixture.links)
    async let second = supplier.verify(fixture.entity, fixture.links)
    let verified = try await (first, second)
    XCTAssertTrue(verified.0)
    XCTAssertTrue(verified.1)
    let opens = await fixture.materials.requested.count
    XCTAssertEqual(opens, 4, "Every verification owns both independent cuts")
  }

  func testDuplicateAndMalformedReferencesAreRejectedBeforeMaterialAccess() async throws {
    let fixture = try await fixture()
    defer { fixture.remove() }
    let supplier = try await fixture.supplier()
    for invalid in [links(attachments: ["duplicate", "duplicate"]), links(attachments: ["../file"]),
      Links(comments: CloudValue(.object([])), attachments: [], runHistory: [])] {
      _ = await failure { _ = try await supplier.ready(fixture.entity, invalid) }
    }
    let requests = await fixture.materials.requested
    XCTAssertTrue(requests.isEmpty)
    _ = await failure { _ = try await supplier.readback("") }
    let reads = await fixture.owner.readbacks
    XCTAssertEqual(reads, 0, "Malformed readback identity refuses before the real owner query")
  }

  func testRetiredSupplierCannotReadOrDetachReplacementOwner() async throws {
    let old = try await fixture(attachmentsOnly: true)
    let new = try await fixture(attachmentsOnly: true)
    defer { old.remove(); new.remove() }
    let oldSupplier = try await old.supplier(), newSupplier = try await new.supplier()
    old.account.invalidate()
    _ = await failure { _ = try await oldSupplier.ready(old.entity, old.links) }
    let ready = try await newSupplier.verify(new.entity, new.links)
    XCTAssertTrue(ready)
    let oldOpens = await old.materials.requested.count
    XCTAssertEqual(oldOpens, 0, "Retired verification refuses before opening old material")
  }

  func testRealTaskWriterRefusesRevokedAccountWithoutChangingScratchStore() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let persistence = try BackendTaskPersistence(directory: root, ownership: .exclusive)
    let store = BackendTaskStore(persistence: persistence)
    try await store.start()
    let task = taskRow(title: "Before")
    _ = try await store.put(task, now: true)
    let before = try persistence.read("tasks.json")
    let account = CloudArrivalWriteLifetime()
    account.invalidate()
    let error = await failure {
      try await store.arrivalE2Write(task.setting("title", .string("After")), trash: false, lifetime: account)
    }
    XCTAssertTrue(error is CancellationError)
    XCTAssertEqual(try persistence.read("tasks.json"), before)
  }

  func testRealRetainedTaskCaptureAndReopenedReadbackUseSameScratchOwner() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try CloudBrainAgentsAccount(subjectHash: String(repeating: "d", count: 64), deviceID: device)
    let store = BackendTaskStore(persistence: try .init(directory: root, ownership: .exclusive))
    try await store.start()
    let lifetime = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let records = try CloudBrainAgentsStore(directory: account.directory(owner: root, namespace: "records"), account: account, clock: .service { 1000 })
    try store.recordDeletes.bind(store: records, account: account)
    try await store.arrivalActivate(account: account, keyEpoch: 1, lifetime: lifetime, enabled: { true })
    _ = try await store.put(taskRow(title: "Original"), now: true)
    let owner = BackendCloudKindsTasks(store: store, projects: { [] })
    owner.configureDeleteRule(gate: { true }, macNames: { _ in "Fixture computer" }, serviceTime: { 1000 })
    let origins = try CloudBrainRecordOrigins(cloudFolder: root.appendingPathComponent("cloud"), account: account.subjectHash)
    let adapter = try owner.adapter(store: records, account: account, origins: origins)
    let snapshot = try await adapter.snapshot(cut: .init(snapshotId: UUID().uuidString.lowercased(), at: 1000, watermarks: [:]))
    let original = try XCTUnwrap(snapshot.operations.first { $0.entityId == "task:local:fixture" })
    let cache = RangeCache(root: root), material = MaterialProbe([])
    let supplier = try await Supplier.assemble(owner: store,
      content: .init(retain: { try await cache.retain($0, read: $1) },
        read: { try await cache.read($0, offset: $1, maximum: $2) }),
      delivery: .init(lease: .init(account: lifetime, attachment: attachment), check: {},
        reopen: { try await material.reopen($0, $1) }), lifetime: lifetime)
    let before = try supplier.original(original)
    let newer = taskRow(title: "Newer").setting("detail", .object([.init("comments", .array([
      .object([.init("id", .string("comment")), .init("body", .string("New current comment"))])
    ])), .init("attachments", .array([]))]))
    _ = try await store.put(newer, now: true)
    XCTAssertTrue(try BackendArrivalE2Tasks.equal(supplier.original(original), before))
    let readback = try await supplier.readback(original.entityId)
    XCTAssertNotEqual(readback.comments, before.comments)
    XCTAssertEqual(readback.comments.raw.elements?.first?["body"].string, "New current comment")
    let tasks = try await store.all(includeTrash: true)
    XCTAssertTrue(tasks.allSatisfy { $0.sessionID == nil })
    await store.cloudDetach()
    let error = await failure { _ = try await supplier.readback(original.entityId) }
    XCTAssertEqual(error as? CloudFailure, .unavailable)
  }

  func testRealHistoryRestoreWritesInertArchiveWithoutTaskOrSessionStart() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = BackendTaskStore(persistence: try .init(directory: root, ownership: .exclusive))
    try await store.start()
    let lifetime = CloudArrivalWriteLifetime()
    let account = try CloudBrainAgentsAccount(subjectHash: String(repeating: "d", count: 64), deviceID: device)
    let records = try CloudBrainAgentsStore(directory: account.directory(owner: root, namespace: "records"), account: account, clock: .service { 1000 })
    try store.recordDeletes.bind(store: records, account: account)
    try await store.arrivalActivate(account: account, keyEpoch: 1, lifetime: lifetime, enabled: { true })
    let authority = BackendArrivalW5Browser.Authority(lifetime: lifetime, current: {})
    let run = NativeRPCValue.object([.init("id", .string("historic-run")), .init("agent_id", .string("seat")),
      .init("session_id", .string("historic-session")), .init("started_at", .number(100)),
      .init("running", .bool(true)), .init("autostart", .bool(true)), .init("pendingSend", .bool(true))])
    let record = BackendArrivalHistory.Record(category: .taskRun, id: "historic-run", value: CloudValue(run))
    let entry = try BackendArrivalHistory.entry(record, revision: .init(id: UUID().uuidString.lowercased(),
      parents: [], deviceId: device, modifiedAt: 100, keyEpoch: 1))
    let history = BackendArrivalHistory(ports: .init(inventory: { throw CloudFailure.unavailable },
      authorize: { try await authority.check() }, disposition: { _ in .required }, isPublished: { _ in false },
      filesVerified: { $0.files.isEmpty }, mergeRetaining: { try await store.arrivalHistoryMerge($0, authority: authority) },
      verify: { try await store.arrivalHistoryVerify($0, authority: authority) },
      removal: { _ in throw BackendArrivalW8Delete.Failure.unavailable }))
    let receipt = try await history.place(entry)
    XCTAssertEqual(receipt.recordId, entry.recordId)
    XCTAssertEqual(receipt.versionId, entry.versionId)
    let verified = try await history.verify(entry)
    XCTAssertTrue(verified)
    let tasks = try await store.all(includeTrash: true)
    XCTAssertTrue(tasks.isEmpty)
    let saved = try BackendTaskPersistence(directory: root).read("task-runs.json")
    XCTAssertEqual(saved?["agentRuns"].elements?.count, 1)
    XCTAssertTrue(saved?["agentRuns"].elements?.first?["running"].isNullish == true)
    XCTAssertTrue(saved?["agentRuns"].elements?.first?["autostart"].isNullish == true)
    XCTAssertTrue(saved?["agentRuns"].elements?.first?["pendingSend"].isNullish == true)
    let reopened = BackendTaskStore(persistence: try .init(directory: root, ownership: .exclusive))
    try await reopened.start()
    try reopened.recordDeletes.bind(store: records, account: account)
    try await reopened.arrivalActivate(account: account, keyEpoch: 1, lifetime: lifetime, enabled: { true })
    let inventory = try await reopened.arrivalHistoryInventory(keyEpoch: 1, authority: authority)
    let original = try XCTUnwrap(inventory.entries.first { $0 == entry })
    let historical = try BackendArrivalHistory.record(original)
    XCTAssertEqual(historical.value.raw["running"].bool, true, "The durable original retains its historical state")
    let reopenedTasks = try await reopened.all(includeTrash: true)
    XCTAssertTrue(reopenedTasks.isEmpty)
  }

  // MARK: Synthetic owner and common-range ports

  private func failure(_ operation: () async throws -> Void,
    file: StaticString = #filePath, line: UInt = #line) async -> (any Error)? {
    do { try await operation(); XCTFail("Expected refusal", file: file, line: line); return nil }
    catch { return error }
  }

  private func links(comments: String = "comment-original", attachments: [String] = [], runs: [String] = []) -> Links {
    .init(comments: CloudValue(.array([.object([.init("id", .string(comments)), .init("body", .string("Exact original")),
      .init("unknown", .string("retained"))])])), attachments: attachments, runHistory: runs)
  }

  private func operation(id: String = UUID().uuidString.lowercased(), payload: NativeRPCValue = .object([])) throws -> CloudOperation {
    let value = CloudValue(payload)
    return .init(v: 1, opId: id, originDevice: device, domain: "tasks", entityId: "task:local:fixture", revision: id,
      parents: [], kind: .put, source: .init(sourceId: "task-list", recordId: "task:local:fixture"),
      createdAt: 1000, payload: value, payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(value)))
  }

  private func taskRow(title: String) -> NativeRPCValue {
    .object([.init("id", .string("local:fixture")), .init("keyId", .string("local")),
      .init("externalTaskId", .string("fixture")), .init("local", .bool(true)), .init("title", .string(title)),
      .init("process", .string("stopped")), .init("stopped", .bool(true)),
      .init("detail", .object([.init("comments", .array([.object([.init("id", .string("comment")),
        .init("body", .string("Original comment"))])])), .init("attachments", .array([]))]))])
  }

  private func scratch() throws -> URL {
    let root = Bundle(for: ArrivalG39Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ArrivalG39-" + UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  private func fixture(empty: Bool = false, attachmentsOnly: Bool = false, bytes: Int = 257) async throws -> Fixture {
    let root = try scratch()
    do {
      let value = links(attachments: empty ? [] : ["attachment-original"], runs: empty || attachmentsOnly ? [] : ["run-original"])
      let op = try operation()
      var materials: [Supplier.Material] = [], files: [URL] = []
      let references = value.attachments.map { Supplier.Reference(kind: .attachment, id: $0) }
        + value.runHistory.map { Supplier.Reference(kind: .runHistory, id: $0) }
      for reference in references {
        let raw = Data((0..<bytes).map { UInt8($0 % 251) })
        let file = root.appendingPathComponent(reference.id)
        try raw.write(to: file, options: .atomic)
        files.append(file)
        let entry = ArrivalEntry(kind: "task-files", recordId: reference.id, projectId: nil, rootId: nil,
          versionId: UUID().uuidString.lowercased(), parents: [], originDeviceId: device, modifiedAt: 100,
          storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: "fixture-task-file",
          payload: CloudValue(.object([])), rawBytes: try .init(Int64(raw.count)), rawSha256: CloudSyncBytes.hash(raw), slices: [])
        materials.append(.init(taskId: op.entityId, reference: reference, entry: entry,
          receipt: .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256),
          read: { try Self.read(file, offset: $0, maximum: $1) }))
      }
      return .init(root: root, files: files, operation: op, links: value,
        owner: OwnerProbe(value), materials: MaterialProbe(materials), cache: RangeCache(root: root))
    } catch { try? FileManager.default.removeItem(at: root); throw error }
  }

  private static func read(_ file: URL, offset: Int64, maximum: Int) throws -> Data {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    try handle.seek(toOffset: UInt64(offset))
    return try handle.read(upToCount: maximum) ?? Data()
  }

  private struct Fixture: Sendable {
    let root: URL
    let files: [URL]
    let operation: CloudOperation
    let links: Links
    let owner: OwnerProbe
    let materials: MaterialProbe
    let cache: RangeCache
    let account = CloudArrivalWriteLifetime()
    let attachment = CloudArrivalWriteLifetime()
    var entity: String { operation.entityId }
    var lease: BackendArrivalW8Delete.Lease { .init(account: account, attachment: attachment) }
    var ownerPort: Supplier.Owner {
      let original = operation, held = links
      return .init(capture: {
        try await owner.captured()
        return { operation in
          guard operation == original else { throw CloudFailure.unavailable }
          return held
        }
      }, readback: { _ in try await owner.readback() })
    }
    var content: Supplier.Content {
      .init(retain: { try await cache.retain($0, read: $1) }, read: { try await cache.read($0, offset: $1, maximum: $2) })
    }
    var delivery: Supplier.Delivery {
      .init(lease: lease, check: {}, reopen: { try await materials.reopen($0, $1) })
    }
    func supplier() async throws -> BackendArrivalE2Tasks.Links {
      try await Supplier.assemble(owner: ownerPort, content: content, delivery: delivery, lifetime: account)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
  }

  private actor OwnerProbe {
    var links: Links
    var failed = false
    var captures = 0
    var readbacks = 0
    init(_ links: Links) { self.links = links }
    func captured() { captures += 1 }
    func replace(_ value: Links) { links = value }
    func failReads() { failed = true }
    func readback() throws -> Links {
      readbacks += 1
      guard !failed else { throw CloudFailure.unavailable }
      return links
    }
  }

  private actor MaterialProbe {
    enum Mode: Equatable, Sendable {
      case normal, missingReceipt, wrongTask, wrongReference, wrongOriginal, wrongRecordReceipt, wrongVersionReceipt, wrongHashReceipt
      case replaceOriginalOnSecondOpen, removed
    }
    let originals: [Supplier.Material]
    var mode: Mode = .normal
    var requested: [Supplier.Reference] = []
    init(_ originals: [Supplier.Material]) { self.originals = originals }
    func setMode(_ mode: Mode) { self.mode = mode }
    func reopen(_ task: String, _ reference: Supplier.Reference) throws -> Supplier.Material {
      requested.append(reference)
      guard let held = originals.first(where: { $0.reference == reference }), mode != .missingReceipt else {
        throw CloudFailure.unavailable
      }
      var entry = held.entry
      if (mode == .replaceOriginalOnSecondOpen && requested.count > 1) || mode == .removed || mode == .wrongOriginal {
        entry = .init(kind: entry.kind, recordId: mode == .wrongOriginal ? "unrelated-original" : entry.recordId,
          projectId: entry.projectId, rootId: entry.rootId,
          versionId: mode == .removed ? entry.versionId : "10000000-0000-4000-8000-000000000009",
          parents: entry.parents, originDeviceId: entry.originDeviceId, modifiedAt: entry.modifiedAt,
          storageClass: entry.storageClass, keyEpoch: entry.keyEpoch, platforms: entry.platforms,
          payloadType: entry.payloadType, payload: entry.payload, rawBytes: entry.rawBytes, rawSha256: entry.rawSha256,
          slices: entry.slices, removed: mode == .removed ? .init(intentId: "10000000-0000-4000-8000-000000000008",
            by: "person", at: 100, scope: "everywhere", mac: entry.originDeviceId,
            group: "10000000-0000-4000-8000-000000000008") : nil)
      }
      let receipt = ArrivalPlacementReceipt(recordId: mode == .wrongRecordReceipt ? "unrelated" : entry.recordId,
        versionId: mode == .wrongVersionReceipt ? "10000000-0000-4000-8000-000000000007" : entry.versionId,
        rawSha256: mode == .wrongHashReceipt ? String(repeating: "0", count: 64) : entry.rawSha256)
      return .init(taskId: mode == .wrongTask ? "unrelated-task" : task,
        reference: mode == .wrongReference ? .init(kind: reference.kind, id: "unrelated-reference") : reference,
        entry: entry, receipt: receipt, read: held.read)
    }
  }

  private actor RangeCache {
    enum ReadFault: Equatable, Sendable { case normal, corrupt, truncated, extraTail, oversized }
    struct Statistics: Sendable { let pins: Int; let reads: Int; let bytesRead: Int; let maximumRead: Int }
    let root: URL
    var pins: [String: URL] = [:]
    var pinCount = 0, readCount = 0, bytesRead = 0, maximumRead = 0
    var fault: ReadFault = .normal
    var atEOF: (@Sendable () -> Void)?
    init(root: URL) { self.root = root }
    func setReadFault(_ fault: ReadFault) { self.fault = fault }
    func setAtEOF(_ callback: @escaping @Sendable () -> Void) { atEOF = callback }
    func statistics() -> Statistics { .init(pins: pinCount, reads: readCount, bytesRead: bytesRead, maximumRead: maximumRead) }
    func retain(_ entry: ArrivalEntry, read: @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original {
      pinCount += 1
      let file = root.appendingPathComponent("pin-" + UUID().uuidString.lowercased())
      try Data().write(to: file)
      let handle = try FileHandle(forWritingTo: file)
      defer { try? handle.close() }
      var hash = SHA256(), offset: Int64 = 0
      while offset < entry.rawBytes.value {
        let bytes = try await read(offset, Int(min(64 * 1024, entry.rawBytes.value - offset)))
        guard !bytes.isEmpty else { throw CloudFailure.unavailable }
        try handle.write(contentsOf: bytes)
        hash.update(data: bytes)
        offset += Int64(bytes.count)
      }
      try handle.synchronize()
      let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
      guard actual == entry.rawSha256 else { throw CloudFailure.checksumMismatch }
      pins[entry.versionId] = file
      return .init(sourceId: "fixture-task-file-owner", originalId: entry.versionId,
        rawBytes: offset, rawSha256: actual, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
    }
    func read(_ original: ArrivalPinnedRangeStage.Original, offset: Int64, maximum: Int) throws -> Data {
      guard let file = pins[original.originalId] else { throw CloudFailure.unavailable }
      readCount += 1
      maximumRead = max(maximumRead, maximum)
      if offset == original.rawBytes { atEOF?(); if fault == .extraTail { return Data([1]) } }
      if fault == .truncated, offset < original.rawBytes { return Data() }
      var bytes = try ArrivalG39Tests.read(file, offset: offset, maximum: maximum)
      if fault == .oversized { bytes = Data(repeating: 0, count: maximum + 1) }
      if fault == .corrupt, !bytes.isEmpty { bytes[0] ^= 1 }
      bytesRead += bytes.count
      return bytes
    }
  }
}
