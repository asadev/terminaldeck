import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Write-only fixtures: actual keeper SQLite/files and actual task writers, never installed data.
final class ArrivalB9KeepersTests: XCTestCase, @unchecked Sendable {
  func testPendingPreservesCapturedScopeAndAttribution() throws {
    for scope in CloudDeleteScope.allCases {
      for by in [CloudDeleteBy.person, .ai] {
        let pending = try ArrivalB9Fixtures.pending(scope: scope, by: by)
        XCTAssertEqual(pending.intent.scope, scope.rawValue)
        XCTAssertEqual(pending.intent.by, by.rawValue)
        XCTAssertEqual(pending.intent.session, "Fixture session")
        XCTAssertEqual(pending.entries[0].parents, [ArrivalB9Fixtures.version])
      }
    }
  }

  func testPendingRefusesMixedLiveAndRemovedEntries() throws {
    let pending = try ArrivalB9Fixtures.pending()
    XCTAssertThrowsError(try BackendArrivalB9KeeperTransactions.pending(entries: [ArrivalB9Fixtures.entry(), pending.entries[0]],
      intent: ArrivalB9Fixtures.actor().intent(place: "note", scope: .everywhere)))
  }

  func testPendingRefusesCloudOnlyForTasksAndSeats() throws {
    for kind in ["tasks", "seats", "agents"] {
      XCTAssertThrowsError(try BackendArrivalB9KeeperTransactions.pending(entries: [ArrivalB9Fixtures.entry(kind: kind)],
        intent: ArrivalB9Fixtures.actor().intent(place: "note", scope: .cloud)))
    }
  }

  func testCrashAfterKeepAndPendingSurvivesReopening() throws {
    let root = try scratch(), pending = try ArrivalB9Fixtures.pending(), expected = try ArrivalB9Fixtures.entry()
    do {
      let keeper = BackendCloudVersionKeeper(root: root)
      try keeper.arrivalRetain(action: BackendArrivalB9KeeperTransactions.actionIdentity(pending), itemKey: "memory:note", kind: "memory", content: Data("kept".utf8))
      try CloudDeleteState(files: keeper.database()).arrivalPrepare(pending, expected: [expected], actor: ArrivalB9Fixtures.actor())
    }
    let reopened = BackendCloudVersionKeeper(root: root)
    let actions = try CloudDeleteState(files: reopened.database()).arrivalActions()
    XCTAssertEqual(actions.count, 1)
    XCTAssertFalse(try XCTUnwrap(actions.first).applied)
    XCTAssertEqual(actions.first?.expected, [expected])
    XCTAssertEqual(actions.first?.actor?.macName, "Fixture computer")
    XCTAssertEqual(reopened.content(kind: "memory", sha256: CloudSyncBytes.hash(Data("kept".utf8))), Data("kept".utf8))
  }

  func testCrashAfterReceiptBeforeAcknowledgementReplaysExactReceipt() throws {
    let root = try scratch(), pending = try ArrivalB9Fixtures.pending()
    do {
      let state = try CloudDeleteState(files: BackendCloudVersionKeeper(root: root).database())
      try state.arrivalPrepare(pending, expected: [ArrivalB9Fixtures.entry()])
      try state.arrivalApplied(pending)
      try state.arrivalRecordPublication(pending, receipt: ArrivalB9Fixtures.receipt())
    }
    let state = try CloudDeleteState(files: BackendCloudVersionKeeper(root: root).database())
    let action = try XCTUnwrap(state.arrivalActions().first)
    XCTAssertTrue(action.applied)
    XCTAssertNil(action.receipt)
    XCTAssertEqual(action.pending.publicationReceipt, try ArrivalB9Fixtures.receipt())
    XCTAssertEqual(action.pending, pending)
  }

  func testWrongExpectedRevisionCannotReplacePending() throws {
    let state = try state(), pending = try ArrivalB9Fixtures.pending()
    XCTAssertThrowsError(try state.arrivalPrepare(pending, expected: [ArrivalB9Fixtures.entry(version: ArrivalB9Fixtures.otherVersion)]))
    XCTAssertTrue(try state.arrivalActions().isEmpty)
  }

  func testWrongActionCannotAcknowledgePending() throws {
    let state = try state(), pending = try ArrivalB9Fixtures.pending()
    try state.arrivalPrepare(pending, expected: [ArrivalB9Fixtures.entry()])
    try state.arrivalApplied(pending)
    let other = try ArrivalB9Fixtures.pending(group: ArrivalB9Fixtures.otherGroup)
    XCTAssertThrowsError(try state.arrivalPublished(other, receipt: ArrivalB9Fixtures.receipt()))
    XCTAssertNil(try state.arrivalActions().first?.receipt)
  }

  func testReceiptReplayIsExactAndDifferentReceiptIsRefused() throws {
    let state = try state(), pending = try ArrivalB9Fixtures.pending(), receipt = try ArrivalB9Fixtures.receipt()
    try state.arrivalPrepare(pending, expected: [ArrivalB9Fixtures.entry()])
    try state.arrivalApplied(pending)
    XCTAssertEqual(try state.arrivalPublished(pending, receipt: receipt), receipt.committedAt)
    XCTAssertEqual(try state.arrivalPublished(pending, receipt: receipt), receipt.committedAt)
    XCTAssertThrowsError(try state.arrivalPublished(pending, receipt: ArrivalB9Fixtures.receipt(at: receipt.committedAt + 1)))
  }

  func testReceiptCannotCrossAnUnrelatedAction() throws {
    let state = try state(), first = try ArrivalB9Fixtures.pending(), second = try ArrivalB9Fixtures.pending(group: ArrivalB9Fixtures.otherGroup)
    for action in [first, second] {
      try state.arrivalPrepare(action, expected: [ArrivalB9Fixtures.entry()])
      try state.arrivalApplied(action)
    }
    _ = try state.arrivalPublished(first, receipt: ArrivalB9Fixtures.receipt())
    XCTAssertThrowsError(try state.arrivalPublished(second, receipt: ArrivalB9Fixtures.receipt()))
  }

  func testAccountNamespaceNeverReturnsAnotherAccountsPendingOrOriginals() throws {
    let keeper = BackendCloudVersionKeeper(root: try scratch()), db = try keeper.database()
    let first = try CloudDeleteState(files: db, arrivalScope: "first"), second = try CloudDeleteState(files: db, arrivalScope: "second")
    try first.arrivalRemember(ArrivalB9Fixtures.entry())
    try first.arrivalPrepare(ArrivalB9Fixtures.pending(), expected: [ArrivalB9Fixtures.entry()])
    XCTAssertTrue(try second.arrivalOriginals().isEmpty)
    XCTAssertTrue(try second.arrivalActions().isEmpty)
  }

  func testCommittedAtControlsDeadlineRatherThanActionTime() throws {
    let pending = try ArrivalB9Fixtures.pending(), receipt = try ArrivalB9Fixtures.receipt(at: 9_000_000)
    XCTAssertNotEqual(pending.intent.at, receipt.committedAt)
    XCTAssertEqual(try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: receipt), receipt.committedAt)
    XCTAssertEqual(try BackendArrivalW8Delete.retentionEnd(receipt.committedAt), 2_601_000_000)
  }

  func testNoLocalClockFallbackForMissingOrOverflowingServiceTime() throws {
    for at in [Int64(0), -1, Int64.max] {
      XCTAssertThrowsError(try BackendArrivalB9KeeperTransactions.acceptedAt(ArrivalB9Fixtures.pending(), receipt: ArrivalB9Fixtures.receipt(at: at)))
    }
  }

  func testPendingRetentionCannotBeSweptBeforeReceipt() throws {
    let keeper = BackendCloudVersionKeeper(root: try scratch()), bytes = Data("retained until acceptance".utf8)
    let pending = try ArrivalB9Fixtures.pending()
    try keeper.arrivalRetain(action: BackendArrivalB9KeeperTransactions.actionIdentity(pending), itemKey: "memory:note", kind: "memory", content: bytes)
    _ = try keeper.binPut(kind: "memory", itemKey: "memory:note", name: "Note", place: nil, path: "note", removedAt: 1,
      device: ArrivalB9Fixtures.device, content: bytes, shown: true, now: 1)
    XCTAssertEqual(try keeper.sweep(before: Int64.max), 0)
    XCTAssertNotNil(keeper.content(kind: "memory", sha256: CloudSyncBytes.hash(bytes)))
  }

  func testAcceptedRetentionExpiresAtServiceDeadline() throws {
    let keeper = BackendCloudVersionKeeper(root: try scratch()), bytes = Data("ordinary note".utf8)
    let pending = try ArrivalB9Fixtures.pending(), receipt = try ArrivalB9Fixtures.receipt()
    try keeper.arrivalRetain(action: BackendArrivalB9KeeperTransactions.actionIdentity(pending), itemKey: "memory:note", kind: "memory", content: bytes)
    _ = try keeper.binPut(kind: "memory", itemKey: "memory:note", name: "Note", place: nil, path: "note", removedAt: 1,
      device: ArrivalB9Fixtures.device, content: bytes, shown: true, now: 1)
    try keeper.arrivalAccept(pending, receipt: receipt)
    let end = try BackendArrivalW8Delete.retentionEnd(receipt.committedAt)
    XCTAssertEqual(try keeper.sweep(before: end - 1), 0)
    XCTAssertEqual(try keeper.sweep(before: end), 1)
    XCTAssertNil(keeper.content(kind: "memory", sha256: CloudSyncBytes.hash(bytes)))
  }

  func testKeeperPreservesExactOriginalRevisionAndPublishedEntry() throws {
    let root = try scratch(), entry = try ArrivalB9Fixtures.entry(), sha = CloudSyncBytes.hash(Data("bytes".utf8))
    let original = BackendArrivalProjects.Version(id: entry.versionId, parents: entry.parents, deviceId: entry.originDeviceId,
      modifiedAt: entry.modifiedAt, published: entry)
    try BackendCloudVersionKeeper(root: root).arrivalRememberOriginal(original, itemKey: "note", sha256: sha)
    let found = try XCTUnwrap(BackendCloudVersionKeeper(root: root).arrivalOriginalVersion(itemKey: "note", sha256: sha))
    XCTAssertEqual(found.id, original.id)
    XCTAssertEqual(found.parents, original.parents)
    XCTAssertEqual(found.modifiedAt, original.modifiedAt)
    XCTAssertEqual(found.published, entry)
  }

  func testOriginalRevisionCannotBeRestampedFromSameBytes() throws {
    let keeper = BackendCloudVersionKeeper(root: try scratch()), sha = CloudSyncBytes.hash(Data())
    let original = BackendArrivalProjects.Version(id: ArrivalB9Fixtures.version, parents: [], deviceId: ArrivalB9Fixtures.device, modifiedAt: 7)
    try keeper.arrivalRememberOriginal(original, itemKey: "note", sha256: sha)
    XCTAssertThrowsError(try keeper.arrivalRememberOriginal(.init(id: ArrivalB9Fixtures.otherVersion, parents: [],
      deviceId: ArrivalB9Fixtures.device, modifiedAt: 8), itemKey: "note", sha256: sha))
  }

  func testOrdinaryKeeperRefusesSecretAndRawChatKinds() throws {
    let keeper = BackendCloudVersionKeeper(root: try scratch())
    let sealed = try XCTUnwrap(AES.GCM.seal(Data("synthetic encrypted reference".utf8), using: SymmetricKey(size: .bits256)).combined)
    for kind in ["keys", "browser-logins", "provider-chat", "app-chats", "password"] {
      XCTAssertThrowsError(try keeper.arrivalRetain(action: "fixture", itemKey: "opaque-reference", kind: kind, content: sealed))
    }
  }

  func testReadbackFailureDoesNotReplaceKnownContent() throws {
    let keeper = BackendCloudVersionKeeper(root: try scratch()), known = Data("known bytes".utf8)
    let sha = CloudSyncBytes.hash(known)
    try keeper.store(kind: "memory", sha256: sha, content: known)
    XCTAssertThrowsError(try keeper.store(kind: "memory", sha256: String(repeating: "z", count: 64), content: Data("bad".utf8)))
    XCTAssertEqual(keeper.content(kind: "memory", sha256: sha), known)
  }

  func testFailedSQLitePendingCommitLeavesRetainedBytes() throws {
    let keeper = BackendCloudVersionKeeper(root: try scratch()), db = try keeper.database(), bytes = Data("keep first".utf8)
    let state = try CloudDeleteState(files: db), pending = try ArrivalB9Fixtures.pending()
    try keeper.arrivalRetain(action: BackendArrivalB9KeeperTransactions.actionIdentity(pending), itemKey: "memory:note", kind: "memory", content: bytes)
    _ = try state.arrivalActions()
    try db.exec("CREATE TRIGGER refuse_b9_pending BEFORE INSERT ON arrival_keeper_actions BEGIN SELECT RAISE(ABORT, 'fixture failure'); END")
    XCTAssertThrowsError(try state.arrivalPrepare(pending, expected: [ArrivalB9Fixtures.entry()]))
    XCTAssertEqual(keeper.content(kind: "memory", sha256: CloudSyncBytes.hash(bytes)), bytes)
  }

  func testPurgeKeepsPendingRecoveryBytesAndUsesSameKeeper() throws {
    let keeper = BackendCloudVersionKeeper(root: try scratch()), bytes = Data("kept".utf8), pending = try ArrivalB9Fixtures.pending()
    try keeper.arrivalRetain(action: BackendArrivalB9KeeperTransactions.actionIdentity(pending), itemKey: "memory:note", kind: "memory", content: bytes)
    _ = try keeper.binPut(kind: "memory", itemKey: "memory:note", name: "Note", place: nil, path: "note", removedAt: 1,
      device: ArrivalB9Fixtures.device, content: bytes, shown: true, now: 1)
    try keeper.arrivalPurge(itemKey: "memory:note")
    XCTAssertEqual(keeper.content(kind: "memory", sha256: CloudSyncBytes.hash(bytes)), bytes)
    try keeper.arrivalAccept(pending, receipt: ArrivalB9Fixtures.receipt())
    try keeper.arrivalPurge(itemKey: "memory:note")
    XCTAssertNil(try keeper.bin(itemKey: "memory:note"))
  }

  func testCancelledActualTaskMutationLeavesCurrentRowOnDisk() async throws {
    let store = try await taskStore(), fence = CloudArrivalWriteLifetime()
    let before = try await store.byID("local:one")
    fence.invalidate()
    do {
      try await BackendArrivalB9KeeperTransactions.$lease.withValue(.init(account: fence, attachment: CloudArrivalWriteLifetime())) {
        try await store.moveToTrash("local:one", deletedBy: ArrivalB9Fixtures.actor())
      }
      XCTFail("Retired owner performed a final write")
    } catch is CancellationError { }
    let after = try await store.byID("local:one")
    XCTAssertEqual(after, before)
  }

  func testTaskFinalExpectedRowComparisonRejectsAnInterveningEdit() async throws {
    let store = try await taskStore()
    let row = try await store.byID("local:one")
    let before = try XCTUnwrap(row)
    _ = try await store.update("local:one", patch: .object([.init("title", .string("New work"))]), now: true)
    do {
      try await store.arrivalMoveToTrash("local:one", actor: ArrivalB9Fixtures.actor(), expected: [], comparing: before,
        lease: .init(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime()))
      XCTFail("Stale row removed newer material")
    } catch CloudFailure.versionChanged { }
    let after = try await store.byID("local:one")
    XCTAssertEqual(after?.value["title"].string, "New work")
  }

  func testLegacyTaskDeleteAndRestoreUseActualTrashAndOneIntent() async throws {
    let store = try await taskStore(), actor = ArrivalB9Fixtures.actor()
    try await store.moveToTrash("local:one", deletedBy: actor)
    let absent = try await store.byID("local:one"), trash = try await store.inTrash()
    XCTAssertNil(absent)
    XCTAssertEqual(trash.first?.value["deletedGroup"].string, actor.group)
    XCTAssertEqual(trash.first?.value["deletedScope"].string, "everywhere")
    _ = try await store.restore("local:one")
    let restored = try await store.byID("local:one")
    XCTAssertNotNil(restored)
  }

  func testVerifiedReceiverCreatesPublicationCapability() async throws {
    let signed = try await ArrivalB9Fixtures.verified([ArrivalB9Fixtures.entry()])
    XCTAssertEqual(signed.index.publication, signed.answer)
    XCTAssertTrue(signed.index.isForAccount(ArrivalB9Fixtures.subject))
    XCTAssertFalse(signed.index.isForAccount(ArrivalB9Fixtures.otherSubject))
  }

  func testInvalidIndexSignatureCannotProduceVerifiedPublication() async throws {
    do {
      _ = try await ArrivalB9Fixtures.verified([ArrivalB9Fixtures.entry()], corruptSignature: true)
      XCTFail("Unsigned metadata became a keeper capability")
    } catch CloudFailure.checksumMismatch { }
  }

  func testVerifiedReceiveContextKeepsExactServiceGeneration() throws {
    let state = try state(), pending = try ArrivalB9Fixtures.pending(), entry = pending.entries[0]
    try state.arrivalReceived(entry, generation: .init(7), committedAt: 10_000)
    try state.arrivalReceived(entry, generation: .init(7), committedAt: 10_000)
    XCTAssertThrowsError(try state.arrivalReceived(entry, generation: .init(8), committedAt: 10_001))
  }

  func testActualAcknowledgementRequiresReceiverVerifiedReceiptAssociation() async throws {
    let pending = try ArrivalB9Fixtures.pending()
    let verified = try await ArrivalB9Fixtures.verified(pending.entries, intent: pending.intent)
    let receipt = ArrivalIndexPublished(requestId: verified.answer.requestId, generation: verified.answer.generation,
      parentGeneration: try .init(1), descriptorHash: verified.answer.descriptorHash, inventory: verified.answer.inventory,
      sequence: try .init(8), committedAt: try XCTUnwrap(verified.answer.committedAt))
    XCTAssertThrowsError(try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: receipt))
    try BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(verified.index) {
      try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: receipt)
      XCTAssertThrowsError(try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending,
        receipt: ArrivalB9Fixtures.receipt()))
    }
  }

  func testActualTaskRetentionDeadlineDoesNotStartBeforeAcceptance() throws {
    let state = try state(), pending = try ArrivalB9Fixtures.pending()
    try state.arrivalPrepare(pending, expected: [ArrivalB9Fixtures.entry()])
    XCTAssertEqual(try state.arrivalDeadline(entity: "note", group: pending.intent.group), Int64.max)
    try state.arrivalApplied(pending)
    _ = try state.arrivalPublished(pending, receipt: ArrivalB9Fixtures.receipt(at: 25_000))
    XCTAssertEqual(try state.arrivalDeadline(entity: "note", group: pending.intent.group), 2_592_025_000)
  }

  func testActualTaskHistoryProvidesExplicitZeroFromItsExistingArchive() async throws {
    let root = Bundle(for: ArrivalB9KeepersTests.self).bundleURL.deletingLastPathComponent()
      .appendingPathComponent("arrival-b9-history-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    let store = BackendTaskStore(persistence: try .init(directory: root, ownership: .exclusive))
    try await store.start()
    try await store.cloudAttach(.init(subjectHash: String(repeating: "c", count: 64), deviceID: ArrivalB9Fixtures.device))
    let authority = BackendArrivalW5Browser.Authority(lifetime: CloudArrivalWriteLifetime(), current: {})
    await store.cloudDetach()
    let account = try CloudBrainAgentsAccount(subjectHash: String(repeating: "b", count: 64), deviceID: ArrivalB9Fixtures.device)
    try await store.cloudAttach(account)
    let graph = try CloudBrainAgentsStore(directory: account.directory(owner: root, namespace: "records"), account: account, clock: .service { 100 })
    try store.recordDeletes.bind(store: graph, account: account)
    try await store.arrivalActivate(account: account, keyEpoch: 4, lifetime: authority.lifetime, enabled: { true })
    let inventory = try await store.arrivalHistoryInventory(keyEpoch: 4, authority: authority)
    XCTAssertEqual(inventory.coverage, [.init(category: .taskRun, items: 0, complete: true)])
    XCTAssertTrue(inventory.entries.isEmpty)
  }

  func testActualSeatDeleteRemainsEverywhereForLegacyCloudButton() async throws {
    let root = try scratch()
    let config = try BackendTaskConfiguration(persistence: .init(directory: root.appendingPathComponent("remote"), ownership: .exclusive),
      creatorHistoryURL: root.appendingPathComponent("hoot-log/actions.jsonl"), secrets: BackendConnectedTasksMemorySecrets())
    try await config.start()
    _ = try await config.saveAgent(.object([.init("id", .string("fixture-reviewer")), .init("name", .string("Fixture reviewer")),
      .init("provider", .string("claude")), .init("instructions", .string("Keep this instruction with the seat."))]))
    let owner = BackendCloudLeanAgents(config: config)
    let group = try await owner.deleteItems([.init(id: "agent:fixture-reviewer", kind: "agent", name: "Fixture reviewer")],
      scope: .cloud, by: ArrivalB9Fixtures.actor())
    let absent = try await config.agent("fixture-reviewer")
    XCTAssertNil(absent)
    XCTAssertEqual(group.id, ArrivalB9Fixtures.group)
    let intent = try config.recordDeletes.intent("agent:fixture-reviewer")
    XCTAssertEqual(intent?.scope, .everywhere)
  }

  func testVersionChoiceUsesAncestryBeforeClockAndRefusesMissingAncestry() throws {
    let parent = try ArrivalB9Fixtures.entry()
    let child = ArrivalEntry(kind: parent.kind, recordId: parent.recordId, projectId: parent.projectId, rootId: nil,
      versionId: ArrivalB9Fixtures.otherVersion, parents: [parent.versionId], originDeviceId: parent.originDeviceId,
      modifiedAt: 1, storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: parent.payloadType,
      payload: parent.payload, rawBytes: parent.rawBytes, rawSha256: parent.rawSha256, slices: [])
    XCTAssertTrue(try BackendArrivalB9KeeperTransactions.preferred(child, over: parent, known: [parent, child]))
    XCTAssertFalse(try BackendArrivalB9KeeperTransactions.preferred(parent, over: child, known: [parent, child]))
    let unknown = ArrivalEntry(kind: parent.kind, recordId: parent.recordId, projectId: nil, rootId: nil,
      versionId: ArrivalB9Fixtures.group, parents: [ArrivalB9Fixtures.otherGroup], originDeviceId: parent.originDeviceId,
      modifiedAt: 200, storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: parent.payloadType,
      payload: parent.payload, rawBytes: .zero, rawSha256: parent.rawSha256, slices: [])
    XCTAssertThrowsError(try BackendArrivalB9KeeperTransactions.preferred(parent, over: unknown, known: [parent, unknown]))
  }

  func testVerifiedAcknowledgementRequiresTheMatchingSignedGeneration() async throws {
    let pending = try ArrivalB9Fixtures.pending()
    let signed = try await ArrivalB9Fixtures.verified(pending.entries, intent: pending.intent)
    let receipt = ArrivalIndexPublished(requestId: signed.answer.requestId, generation: signed.answer.generation,
      parentGeneration: try .init(signed.answer.generation.value - 1), descriptorHash: signed.answer.descriptorHash,
      inventory: signed.answer.inventory, sequence: try .init(9), committedAt: try XCTUnwrap(signed.answer.committedAt))
    try BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(signed.index) {
      try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: receipt)
      XCTAssertThrowsError(try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending,
        receipt: ArrivalB9Fixtures.receipt(at: receipt.committedAt + 1)))
    }
  }

  func testNoVerifiedAcknowledgementCapabilityCannotClearAnOwnerAction() throws {
    XCTAssertThrowsError(try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(ArrivalB9Fixtures.pending(),
      receipt: ArrivalB9Fixtures.receipt()))
  }

  private func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-b9-" + UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return root
  }
  private func state() throws -> CloudDeleteState { try .init(files: BackendCloudVersionKeeper(root: scratch()).database()) }
  private func taskStore() async throws -> BackendTaskStore {
    let store = BackendTaskStore(persistence: try .init(directory: scratch(), ownership: .exclusive))
    try await store.start()
    _ = try await store.put(.object([
      .init("id", .string("local:one")), .init("keyId", .string("local")), .init("externalTaskId", .string("one")),
      .init("title", .string("Fixture task")), .init("local", .bool(true)), .init("crmStatus", .string("To-Do")),
      .init("project", .string("")), .init("process", .string("stopped")), .init("sessionId", .null),
      .init("assignee", .object([.init("kind", .string("none"))])), .init("notes", .array([]))
    ]), now: true)
    return store
  }
}

/// All cryptography and service answers below belong to synthetic test accounts.
enum ArrivalB9Fixtures {
  static let subject = "10000000-0000-4000-8000-000000000001"
  static let otherSubject = "10000000-0000-4000-8000-000000000002"
  static let device = "20000000-0000-4000-8000-000000000001"
  static let version = "30000000-0000-4000-8000-000000000001"
  static let otherVersion = "30000000-0000-4000-8000-000000000002"
  static let group = "40000000-0000-4000-8000-000000000001"
  static let otherGroup = "40000000-0000-4000-8000-000000000002"
  static let request = "50000000-0000-4000-8000-000000000001"
  static let rootKey = Data(repeating: 17, count: 32)
  static func actor(by: CloudDeleteBy = .person, group: String = group) -> CloudDeleteActor {
    .init(by: by, mac: device, macName: "Fixture computer", session: "Fixture session", agent: "Fixture agent", at: 1_000, group: group)
  }
  static func entry(kind: String = "memory", version: String = version, record: String = "note") throws -> ArrivalEntry {
    .init(kind: kind, recordId: record, projectId: nil, rootId: nil, versionId: version, parents: [], originDeviceId: device,
      modifiedAt: 100, storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: "record", payload: CloudValue(.object([])),
      rawBytes: .zero, rawSha256: CloudSyncBytes.hash(Data()), slices: [])
  }
  static func pending(scope: CloudDeleteScope = .everywhere, by: CloudDeleteBy = .person, group: String = group) throws -> BackendArrivalW8Delete.PendingPublication {
    try BackendArrivalB9KeeperTransactions.pending(entries: [entry()], intent: actor(by: by, group: group).intent(place: "note", scope: scope))
  }
  static func inventory(_ entries: [ArrivalEntry]) throws -> ArrivalInventory {
    let measured = entries.filter { $0.removed == nil }, summary = try ArrivalWholeSetProof.records(measured)
    let kinds = try Set(entries.map(\.kind)).sorted().map { kind -> ArrivalInventoryKind in
      let cut = try ArrivalWholeSetProof.records(measured.filter { $0.kind == kind })
      return .init(kind: kind, items: try .init(cut.count), bytes: try .init(cut.bytes), root: cut.root)
    }
    let branches = try kinds.map { kind in ArrivalInventoryLeaf(id: kind.kind,
      summary: .init(count: kind.items.value, bytes: kind.bytes.value, root: kind.root)) }
    return .init(complete: true, items: try .init(summary.count), bytes: try .init(summary.bytes),
      root: try ArrivalWholeSetProof.branches(branches).root, kinds: kinds)
  }
  static func receipt(at: Int64 = 5_000) throws -> ArrivalIndexPublished {
    .init(requestId: request, generation: try .init(2), parentGeneration: try .init(1), descriptorHash: String(repeating: "a", count: 64),
      inventory: try inventory([entry()]), sequence: try .init(8), committedAt: at)
  }

  struct Verified: Sendable { let index: ArrivalVerifiedIndex; let answer: ArrivalIndexAnswer; let receiver: CloudArrivalReceiver }
  static func verified(_ entries: [ArrivalEntry], intent: ArrivalDeleteIntent? = nil,
    committedAt: Int64? = 5_000, corruptSignature: Bool = false,
    generation: Int64 = 2, deviceId: String = device, requestId: String = request) async throws -> Verified {
    let key = P256.Signing.PrivateKey(), jwk = try CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation)
    let inventory = try inventory(entries), sink = Parts(key: jwk)
    let header = ArrivalIndexHeader(projectId: nil, generation: try .init(generation), parentGenerations: [try .init(generation - 1)], scanComplete: true,
      kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: inventory.bytes)
    var stream = try CloudArrivalWire.encode(header) + Data([10])
    for entry in entries.sorted(by: { [$0.kind, $0.projectId ?? "", $0.recordId, $0.versionId].lexicographicallyPrecedes([$1.kind, $1.projectId ?? "", $1.recordId, $1.versionId]) }) {
      stream += try CloudArrivalWire.encode(entry); stream.append(10)
    }
    let payload = stream
    let signer: CloudSyncSigner = { CloudSecretsCrypto.encode(try key.signature(for: $0).rawRepresentation) }
    let codec = CloudArrivalBundle(context: .init(subject: subject, projectId: nil, kind: "account", storageClass: .brain,
      keyEpoch: 1, createdBy: deviceId, createdAt: 1_000, format: CloudArrivalWire.indexFormat))
    let descriptor = try await codec.sealIndex(rootKey: rootKey, signer: signer, read: { offset, maximum in
      let begin = Int(offset)
      guard begin < payload.count else { return Data() }
      return payload.subdata(in: begin..<min(payload.count, begin + maximum))
    }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine, emit: { part, bytes in await sink.put(part.n, bytes) })
    await sink.descriptor(descriptor)
    let draft = ArrivalPublishIndexRequest(requestId: requestId, scope: "account", projectId: nil, parentGeneration: try .init(generation - 1),
      descriptorHash: try CloudArrivalWire.descriptorHash(descriptor), indexBundleIds: [descriptor.bundleId], inventory: inventory,
      signature: "", deleteIntent: intent)
    let signature = try await signer(CloudArrivalWire.indexSignatureMessage(subject: subject, request: draft))
    let answer = ArrivalIndexAnswer(requestId: requestId, generation: try .init(generation), descriptorHash: draft.descriptorHash,
      indexBundleIds: draft.indexBundleIds, inventory: inventory, createdBy: deviceId,
      signature: corruptSignature ? CloudSecretsCrypto.encode(Data(repeating: 0, count: 64)) : signature,
      deleteIntent: intent, publisherSignPublicJwk: jwk, committedAt: committedAt)
    let receiver = CloudArrivalReceiver(subject: subject, parts: sink, trust: Trust(key: jwk), unlock: Unlock(), placement: NoPlacement())
    let index = try await receiver.readIndex(answer, projectId: nil)
    return .init(index: index, answer: answer, receiver: receiver)
  }
  actor Parts: ArrivalReceivePartPort {
    let key: CloudPublicJWK
    var held: ArrivalDescriptor?
    var bytes: [Int: Data] = [:]
    init(key: CloudPublicJWK) { self.key = key }
    func put(_ number: Int, _ value: Data) { bytes[number] = value }
    func descriptor(_ descriptor: ArrivalDescriptor) { held = descriptor }
    func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
      guard let held, held.bundleId == bundleId else { throw ArrivalFailure.unavailable }
      return try .init(requestId: request, descriptorHash: CloudArrivalWire.descriptorHash(held), descriptor: held, authorSignPublicJwk: key)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data {
      guard descriptor.bundleId == held?.bundleId, let data = bytes[partNumber] else { throw ArrivalFailure.unavailable }
      return data
    }
  }
  struct Trust: ArrivalReceiveTrustPort {
    let key: CloudPublicJWK
    func authorKey(deviceId: String) throws -> CloudPublicJWK { key }
  }
  struct Unlock: ArrivalUnlockPort {
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
      guard storageClass == .brain, keyEpoch == 1 else { throw ArrivalFailure.unavailable }
      return ArrivalB9Fixtures.rootKey
    }
  }
  struct NoPlacement: ArrivalPlacementPort {
    func stage(entry: ArrivalEntry) throws { throw ArrivalFailure.unavailable }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) throws { throw ArrivalFailure.unavailable }
    func verifyAndCommit(entry: ArrivalEntry) throws -> ArrivalPlacementReceipt { throw ArrivalFailure.unavailable }
    func abandon(entry: ArrivalEntry) {}
  }
}
