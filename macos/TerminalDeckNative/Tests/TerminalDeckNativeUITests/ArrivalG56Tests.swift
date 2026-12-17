import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// Only scratch owners, synthetic account roots and signed fixture publications. Write-only lane.
@MainActor
final class ArrivalG56Tests: XCTestCase {
  private struct Deleted {
    let fixture: B3Fixture
    let original: BackendArrivalW3Keys.Logical
    let pending: BackendArrivalW8Delete.PendingPublication
    let lease: BackendArrivalW8Delete.Lease
    let index: ArrivalVerifiedIndex
    let receipt: ArrivalIndexPublished
  }
  private func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("ArrivalG56-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return root
  }
  private func fixture() async throws -> B3Fixture {
    let value = try await B3Fixture.make(rootURL: scratch())
    addTeardownBlock { await value.graph.seal() }
    return value
  }
  private func refuse(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
    do { try await operation(); XCTFail("Unavailable authority or material was accepted", file: file, line: line) }
    catch { }
  }
  private func deleted() async throws -> Deleted {
    let value = try await fixture()
    let original = try B3Fixture.logical(B3Fixture.record())
    _ = try await value.saved.arrivalMerge(original)
    let entry = try BackendArrivalB3SecretAccess.entry(original)
    let actor = CloudDeleteActor(by: .ai, mac: B3Fixture.device, macName: "Fixture computer",
      session: "Fixture session", agent: "Fixture agent", at: 1_800_000_000_000, group: UUID().uuidString.lowercased())
    let lease = BackendArrivalW8Delete.Lease(account: value.lifetime, attachment: CloudArrivalWriteLifetime())
    let items = try await value.saved.items()
    _ = try await value.saved.arrivalW8Perform(.delete(items, [entry], .everywhere, actor), lease: lease)
    guard case .pending(let actions) = try await value.saved.arrivalW8Perform(.pending, lease: lease) else {
      throw CloudFailure.unavailable
    }
    let pending = try XCTUnwrap(actions.first)
    let index = try await B3SignedIndex.make(value, entries: pending.entries, generation: 2, deleteIntent: pending.intent)
    let publication = try XCTUnwrap(index.publication)
    let receipt = ArrivalIndexPublished(requestId: publication.requestId, generation: publication.generation,
      parentGeneration: try .init(publication.generation.value - 1), descriptorHash: publication.descriptorHash,
      inventory: publication.inventory, sequence: try .init(9), committedAt: try XCTUnwrap(publication.committedAt))
    return .init(fixture: value, original: original, pending: pending, lease: lease, index: index, receipt: receipt)
  }
  private func keys(_ epoch: Int, root: UInt8 = 71, source: String = "api") -> CloudSecretsStoreKeys {
    let bytes = Data(repeating: root, count: 32)
    return .init(epoch: epoch,
      sharedKey: SymmetricKey(data: CloudSecretsCrypto.derive(bytes, salt: Data(), info: "TD-CLOUD-SHARED-ID-1\n\(source)\n\(epoch)")),
      local: SymmetricKey(data: CloudSecretsCrypto.derive(bytes, salt: Data(), info: "TD-CLOUD-DEVICE-HOLD-1\n\(B3Fixture.device)\n\(source)\n\(epoch)")))
  }
  private func holding(_ root: URL, source: String = "api", keys: CloudSecretsStoreKeys) -> URL {
    root.appendingPathComponent(keys.shared(Data(("delete-rule\n" + source).utf8)) + ".sealed")
  }
  private func snapshot(_ root: URL, source: String = "api", keys: CloudSecretsStoreKeys) throws -> BackendProjectSecretFilesDeleteState.Held {
    let box = try AES.GCM.SealedBox(combined: Data(contentsOf: holding(root, source: source, keys: keys)))
    return try JSONDecoder().decode(BackendProjectSecretFilesDeleteState.Held.self, from: AES.GCM.open(box, using: keys.local))
  }
  private func reopen(_ row: Deleted) async throws -> BackendProjectSecretFilesSavedDeleteOwner {
    let owner = B3Fixture.owner(row.fixture.records, directory: row.fixture.directory)
    let graphFence = try await row.fixture.graph.arrivalMutationFence()
    try await owner.arrivalAccount(row.fixture.lifetime, graph: graphFence, subject: B3Fixture.subject.sub)
    await owner.use(keys: try await row.fixture.content.storeKeys(label: "api", epoch: 1))
    return owner
  }

  func testCatalogPersistsExactOriginalDescriptorWithoutChangingLiveCredential() async throws {
    let value = try await fixture(), original = try B3Fixture.logical(B3Fixture.record())
    _ = try await value.saved.arrivalMerge(original)
    let entry = try BackendArrivalB3SecretAccess.entry(original)
    let lease = BackendArrivalW8Delete.Lease(account: value.lifetime, attachment: CloudArrivalWriteLifetime())
    _ = try await value.saved.arrivalW8Perform(.catalog([entry]), lease: lease)
    let key = try await value.content.storeKeys(label: "api", epoch: 1)
    let kept = try snapshot(value.directory.appendingPathComponent("sealed-bin"), keys: key)
    XCTAssertEqual(kept.arrivalCatalogEntries?[entry.versionId], entry)
    XCTAssertEqual(kept.arrivalOriginals?[original.record.recordId], [original])
    let live = await value.records.capture()
    XCTAssertEqual(live, [original.record])
  }

  func testCatalogWrongOriginalFailsWithoutReplacingDurableDescriptor() async throws {
    let value = try await fixture(), original = try B3Fixture.logical(B3Fixture.record())
    _ = try await value.saved.arrivalMerge(original)
    let valid = try BackendArrivalB3SecretAccess.entry(original)
    let wrong = BackendArrivalW3Keys.Logical(record: B3Fixture.record("other synthetic value"), identity: original.identity,
      keyEpoch: original.keyEpoch, file: original.file)
    let lease = BackendArrivalW8Delete.Lease(account: value.lifetime, attachment: CloudArrivalWriteLifetime())
    _ = try await value.saved.arrivalW8Perform(.catalog([valid]), lease: lease)
    let key = try await value.content.storeKeys(label: "api", epoch: 1)
    let path = holding(value.directory.appendingPathComponent("sealed-bin"), keys: key)
    let before = try Data(contentsOf: path)
    await refuse { _ = try await value.saved.arrivalW8Perform(.catalog([BackendArrivalB3SecretAccess.entry(wrong)]), lease: lease) }
    XCTAssertEqual(try Data(contentsOf: path), before)
  }

  func testUnknownLogicalCatalogCannotInventOriginalBytes() async throws {
    let value = try await fixture(), unknown = try B3Fixture.logical(B3Fixture.record())
    let lease = BackendArrivalW8Delete.Lease(account: value.lifetime, attachment: CloudArrivalWriteLifetime())
    await refuse { _ = try await value.saved.arrivalW8Perform(.catalog([BackendArrivalB3SecretAccess.entry(unknown)]), lease: lease) }
    let originals = try await value.saved.arrivalKnown()
    XCTAssertTrue(originals.isEmpty)
    let live = await value.records.capture()
    XCTAssertTrue(live.isEmpty)
  }

  func testRecordPublicationSurvivesCrashWithPendingBodyAndOriginal() async throws {
    let row = try await deleted()
    _ = try await row.fixture.saved.arrivalW8Perform(.recordPublication(row.pending, row.receipt), lease: row.lease)
    let owner = try await reopen(row)
    guard case .pending(let actions) = try await owner.arrivalW8Perform(.pending, lease: row.lease) else { return XCTFail("Missing pending action") }
    XCTAssertEqual(actions.count, 1)
    XCTAssertEqual(actions.first?.entries, row.pending.entries)
    XCTAssertEqual(actions.first?.publicationReceipt, row.receipt)
    let key = try await row.fixture.content.storeKeys(label: "api", epoch: 1)
    let kept = try snapshot(row.fixture.directory.appendingPathComponent("sealed-bin"), keys: key)
    XCTAssertEqual(kept.arrivalOriginals?[row.original.record.recordId], [row.original])
    XCTAssertTrue((kept.arrivalAcceptedPending ?? [:]).isEmpty)
  }

  func testFinalAcknowledgementRequiresPreviouslyRecordedAndVerifiedReceipt() async throws {
    let row = try await deleted()
    await refuse {
      _ = try await BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(row.index) {
        try await row.fixture.saved.arrivalW8Perform(.published(row.pending, row.receipt), lease: row.lease)
      }
    }
    _ = try await row.fixture.saved.arrivalW8Perform(.recordPublication(row.pending, row.receipt), lease: row.lease)
    await refuse { _ = try await row.fixture.saved.arrivalW8Perform(.published(row.pending, row.receipt), lease: row.lease) }
    let owner = try await reopen(row)
    _ = try await BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(row.index) {
      try await owner.arrivalW8Perform(.published(row.pending, row.receipt), lease: row.lease)
    }
    guard case .pending(let actions) = try await owner.arrivalW8Perform(.pending, lease: row.lease) else { return XCTFail("Missing answer") }
    XCTAssertTrue(actions.isEmpty)
    let key = try await row.fixture.content.storeKeys(label: "api", epoch: 1)
    let kept = try snapshot(row.fixture.directory.appendingPathComponent("sealed-bin"), keys: key)
    XCTAssertEqual(kept.arrivalReceipts?[row.pending.intent.group], row.receipt)
    XCTAssertEqual(kept.bin.values.first?.binnedAt, row.receipt.committedAt)
    XCTAssertEqual(kept.bin.values.first?.until, row.receipt.committedAt + CloudBinGroup.retentionMilliseconds)
  }

  func testPublicationReplayDoesNotRewriteCiphertextOrMoveRetentionTime() async throws {
    let row = try await deleted()
    _ = try await row.fixture.saved.arrivalW8Perform(.recordPublication(row.pending, row.receipt), lease: row.lease)
    let key = try await row.fixture.content.storeKeys(label: "api", epoch: 1)
    let path = holding(row.fixture.directory.appendingPathComponent("sealed-bin"), keys: key)
    let before = try Data(contentsOf: path)
    _ = try await row.fixture.saved.arrivalW8Perform(.recordPublication(row.pending, row.receipt), lease: row.lease)
    XCTAssertEqual(try Data(contentsOf: path), before)
  }

  func testDifferentReceiptCannotReplaceRecordedReceipt() async throws {
    let row = try await deleted()
    _ = try await row.fixture.saved.arrivalW8Perform(.recordPublication(row.pending, row.receipt), lease: row.lease)
    let changed = ArrivalIndexPublished(requestId: row.receipt.requestId, generation: row.receipt.generation,
      parentGeneration: row.receipt.parentGeneration, descriptorHash: row.receipt.descriptorHash,
      inventory: row.receipt.inventory, sequence: row.receipt.sequence, committedAt: row.receipt.committedAt + 1)
    await refuse { _ = try await row.fixture.saved.arrivalW8Perform(.recordPublication(row.pending, changed), lease: row.lease) }
    guard case .pending(let actions) = try await row.fixture.saved.arrivalW8Perform(.pending, lease: row.lease) else { return XCTFail("Missing pending") }
    XCTAssertEqual(actions.first?.publicationReceipt, row.receipt)
  }

  func testWrongActionCannotRecordOrClearAnotherPendingRemoval() async throws {
    let row = try await deleted()
    let actor = CloudDeleteActor(by: .person, mac: B3Fixture.device, macName: "Fixture computer", at: 1_800_000_000_000,
      group: UUID().uuidString.lowercased())
    let entry = try BackendArrivalB3SecretAccess.entry(row.original)
    let publication = try BackendArrivalW8Delete.publication([entry], scope: .cloud, actor: actor)
    let other = BackendArrivalW8Delete.PendingPublication(entries: publication.entries, intent: publication.intent)
    await refuse { _ = try await row.fixture.saved.arrivalW8Perform(.recordPublication(other, row.receipt), lease: row.lease) }
    guard case .pending(let actions) = try await row.fixture.saved.arrivalW8Perform(.pending, lease: row.lease) else { return XCTFail("Missing pending") }
    XCTAssertEqual(actions.map(\.intent.group), [row.pending.intent.group])
    XCTAssertNil(actions.first?.publicationReceipt)
  }

  func testFailedReceiptSaveLeavesReplayablePendingAndNeverAcknowledges() async throws {
    let row = try await deleted()
    await row.fixture.saved.arrivalFailSavesForFixture(true)
    await refuse { _ = try await row.fixture.saved.arrivalW8Perform(.recordPublication(row.pending, row.receipt), lease: row.lease) }
    let owner = try await reopen(row)
    guard case .pending(let actions) = try await owner.arrivalW8Perform(.pending, lease: row.lease) else { return XCTFail("Missing pending") }
    XCTAssertEqual(actions.count, 1)
    XCTAssertNil(actions.first?.publicationReceipt)
  }

  func testWrongAccountLeaseCannotRetainReceipt() async throws {
    let row = try await deleted()
    let foreign = BackendArrivalW8Delete.Lease(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime())
    await refuse { _ = try await row.fixture.saved.arrivalW8Perform(.recordPublication(row.pending, row.receipt), lease: foreign) }
    guard case .pending(let actions) = try await row.fixture.saved.arrivalW8Perform(.pending, lease: row.lease) else { return XCTFail("Missing pending") }
    XCTAssertNil(actions.first?.publicationReceipt)
  }

  func testForeignVerifiedAccountCannotAcknowledgeOwnerReceipt() async throws {
    let row = try await deleted()
    _ = try await row.fixture.saved.arrivalW8Perform(.recordPublication(row.pending, row.receipt), lease: row.lease)
    let foreign = try await ArrivalB9Fixtures.verified([ArrivalB9Fixtures.entry()])
    await refuse {
      _ = try await BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(foreign.index) {
        try await row.fixture.saved.arrivalW8Perform(.published(row.pending, row.receipt), lease: row.lease)
      }
    }
    guard case .pending(let actions) = try await row.fixture.saved.arrivalW8Perform(.pending, lease: row.lease) else { return XCTFail("Missing pending") }
    XCTAssertEqual(actions.first?.publicationReceipt, row.receipt)
  }

  func testCatalogFinalCommitHonoursAccountAndAttachmentCancellation() async throws {
    // Expanded: one account retirement and one attachment retirement after the real owner await.
    for retireAccount in [false, true] {
      let value = try await fixture(), records = G56Records(source: "api", directory: try scratch(), domain: .apiKey)
      let stateRoot = try scratch()
      let owner = BackendProjectSecretFilesSavedDeleteOwner(store: records, stateRoot: stateRoot, gate: { true },
        name: { _ in "Fixture credential" }, remove: { _ in throw CloudFailure.unavailable })
      let graphFence = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      try await owner.arrivalAccount(value.lifetime, graph: graphFence, subject: B3Fixture.subject.sub)
      await owner.use(keys: try await value.content.storeKeys(label: "api", epoch: 1))
      let original = try B3Fixture.logical(B3Fixture.record())
      try await owner.arrivalRetain(original)
      let barrier = B3Barrier()
      await records.suspendValidation(barrier)
      let entry = try BackendArrivalB3SecretAccess.entry(original)
      let lease = BackendArrivalW8Delete.Lease(account: value.lifetime, attachment: attachment)
      let task = Task { try await owner.arrivalW8Perform(.catalog([entry]), lease: lease) }
      await barrier.waitForEntry()
      if retireAccount { value.lifetime.invalidate() } else { attachment.invalidate() }
      await barrier.release()
      do { _ = try await task.value; XCTFail("Final keeper write crossed revocation") }
      catch is CancellationError { }
      let key = try oldKeys(value)
      let kept = try snapshot(stateRoot.appendingPathComponent("sealed-bin"), keys: key)
      XCTAssertTrue((kept.arrivalCatalogEntries ?? [:]).isEmpty)
      XCTAssertEqual(value.lifetime.isActive, !retireAccount)
      let merges = await records.mergeCount()
      XCTAssertEqual(merges, 0)
    }
  }

  func testSavedServerAndTaskOwnersDelegateToTheirFencedLogicalWriter() async throws {
    // Expanded: the existing server credential and connected-task credential adapters.
    let sources: [(String, CloudSecretsDomain)] = [("servers", .server), ("tasks", .taskConnection)]
    for (source, domain) in sources {
      let value = try await fixture(), attachment = CloudArrivalWriteLifetime()
      let records = G56Records(source: source, directory: try scratch(), domain: domain)
      let owner = BackendProjectSecretFilesSavedDeleteOwner(store: records, stateRoot: try scratch(), gate: { true },
        name: { _ in "Fixture credential" }, remove: { _ in throw CloudFailure.unavailable })
      let graphFence = try await value.graph.arrivalMutationFence()
      try await owner.arrivalAccount(value.lifetime, graph: graphFence, subject: B3Fixture.subject.sub)
      try await owner.arrivalBind(attachment, graph: graphFence, account: value.lifetime)
      await owner.use(keys: try await value.content.storeKeys(label: source, epoch: 1))
      let record = CloudSecretRecord(sourceId: source, recordId: "credential", domain: domain.rawValue,
        payload: .init(.object([.init("value", .string("synthetic credential"))])))
      let original = try B3Fixture.logical(record)
      let outcome = try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: value.lifetime, attachment: attachment)) {
        try await owner.arrivalMerge(original)
      }
      XCTAssertEqual(outcome, .applied)
      let written = await records.mergeCount()
      XCTAssertEqual(written, 1)
      let known = try await owner.arrivalKnown()
      XCTAssertEqual(known, [original])
    }
  }

  func testRevokedGrantAtFinalKeeperSaveCannotAdoptCatalog() async throws {
    let value = try await fixture(), original = try B3Fixture.logical(B3Fixture.record())
    _ = try await value.saved.arrivalMerge(original)
    let entry = try BackendArrivalB3SecretAccess.entry(original)
    let lease = BackendArrivalW8Delete.Lease(account: value.lifetime, attachment: CloudArrivalWriteLifetime(), allowed: { _ in false })
    await refuse { _ = try await value.saved.arrivalW8Perform(.catalog([entry]), lease: lease) }
    let key = try await value.content.storeKeys(label: "api", epoch: 1)
    let kept = try snapshot(value.directory.appendingPathComponent("sealed-bin"), keys: key)
    XCTAssertTrue((kept.arrivalCatalogEntries ?? [:]).isEmpty)
  }

  func testHistoricalMigrationPreservesHandAndOnlyHereMarksWithOriginals() throws {
    // Expanded: the two existing local deletion dispositions.
    for mark in CloudLocalMark.allCases {
      let root = try scratch(), old = keys(1), current = keys(2, root: 72)
      let original = try B3Fixture.logical(B3Fixture.record())
      do {
        let keeper = BackendProjectSecretFilesDeleteState(root: root, source: "api")
        keeper.use(old)
        try keeper.arrivalAdopt(original); try keeper.arrivalActivate(original)
        try keeper.remember(original.record)
        try keeper.mark(original.record.recordId, mark, at: 147)
      }
      let reopened = BackendProjectSecretFilesDeleteState(root: root, source: "api")
      try reopened.arrivalMigrate(to: current, historical: [old])
      XCTAssertEqual(try reopened.arrivalFind(recordId: original.identity.recordId, version: original.identity.versionId), original)
      XCTAssertEqual(try reopened.mark(original.record.recordId)?.mark, mark)
      let again = BackendProjectSecretFilesDeleteState(root: root, source: "api")
      again.use(current)
      XCTAssertEqual(try again.mark(original.record.recordId)?.mark, mark)
      XCTAssertEqual(try again.arrivalKnown(), [original])
    }
  }

  func testMigrationRetainsProtectedRawReferenceWithoutRewritingMaterial() async throws {
    let value = try await fixture(), bytes = Data("synthetic protected raw material".utf8)
    let material = try await value.access.seal(bytes)
    let record = CloudSecretRecord(sourceId: "api", recordId: "raw-reference", domain: CloudSecretsDomain.apiKey.rawValue,
      payload: .init(.object([.init("reference", .string(material.reference))])))
    let original = try B3Fixture.logical(record)
    let root = try scratch(), old = keys(1), current = keys(2, root: 72)
    let keeper = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    keeper.use(old); try keeper.arrivalAdopt(original); try keeper.arrivalActivate(original)
    let oldCiphertext = try Data(contentsOf: holding(root, keys: old))
    let reopened = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    try reopened.arrivalMigrate(to: current, historical: [old])
    XCTAssertEqual(try reopened.arrivalKnown().first?.record.payload.raw["reference"].string, material.reference)
    XCTAssertEqual(try Data(contentsOf: holding(root, keys: old)), oldCiphertext)
    let reopenedBytes = try await value.access.open(material)
    XCTAssertEqual(reopenedBytes, bytes)
  }

  func testExplicitBringBackAfterMigrationStaysClearedAcrossRestart() throws {
    let root = try scratch(), old = keys(1), current = keys(2, root: 72)
    let keeper = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    keeper.use(old); try keeper.mark("one", .notOnThisMac, at: 147); try keeper.mark("two", .onlyOnThisMac, at: 148)
    try keeper.arrivalMigrate(to: current, historical: [old])
    try keeper.clearMark("one")
    let reopened = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    try reopened.arrivalMigrate(to: current, historical: [old])
    XCTAssertNil(try reopened.mark("one"))
    XCTAssertEqual(try reopened.mark("two")?.mark, .onlyOnThisMac)
  }

  func testMigrationDoesNotResurrectACompletedBringBackRemoval() throws {
    let root = try scratch(), old = keys(1), current = keys(2, root: 72)
    let record = B3Fixture.record()
    let actor = CloudDeleteActor(by: .person, mac: B3Fixture.device, macName: "Fixture computer", at: 147,
      group: UUID().uuidString.lowercased())
    let item = CloudDeleteItem(id: record.recordId, kind: "saved-passwords", name: "Fixture credential", place: "api")
    do {
      let keeper = BackendProjectSecretFilesDeleteState(root: root, source: "api")
      keeper.use(old); try keeper.remember(record)
      let removal = try keeper.prepare(record, item: item, scope: .cloud, actor: actor, binnedAt: 150)
      try keeper.finish(removal)
    }
    let before = try Data(contentsOf: holding(root, keys: old))
    do {
      let keeper = BackendProjectSecretFilesDeleteState(root: root, source: "api")
      keeper.use(current); try keeper.remember(record)
      let removal = try keeper.prepare(record, item: item, scope: .cloud, actor: actor, binnedAt: 150)
      try keeper.finish(removal)
      try keeper.restored(record.recordId, keepHandMark: false)
      try keeper.putBackDone(group: actor.group, id: record.recordId)
    }
    let reopened = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    try reopened.arrivalMigrate(to: current, historical: [old])
    XCTAssertNil(reopened.removal(record.recordId))
    XCTAssertNil(try reopened.mark(record.recordId))
    XCTAssertTrue(try reopened.groups(now: 200).isEmpty)
    XCTAssertEqual(try Data(contentsOf: holding(root, keys: old)), before)
  }

  func testMigrationFailureKeepsHistoricalCiphertextAndCannotPublishNewOriginal() throws {
    let root = try scratch(), old = keys(1), current = keys(2, root: 72)
    let original = try B3Fixture.logical(B3Fixture.record())
    let keeper = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    keeper.use(old); try keeper.arrivalAdopt(original); try keeper.arrivalActivate(original)
    let before = try Data(contentsOf: holding(root, keys: old))
    let reopened = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    reopened.failSaves = true
    XCTAssertThrowsError(try reopened.arrivalMigrate(to: current, historical: [old]))
    XCTAssertEqual(try Data(contentsOf: holding(root, keys: old)), before)
    XCTAssertFalse(FileManager.default.fileExists(atPath: holding(root, keys: current).path))
  }

  func testCorruptHistoricalHoldingCannotBecomeAnEmptySuccessfulMigration() throws {
    let root = try scratch(), old = keys(1), current = keys(2, root: 72)
    try Data("damaged synthetic ciphertext".utf8).write(to: holding(root, keys: old))
    let keeper = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    XCTAssertThrowsError(try keeper.arrivalMigrate(to: current, historical: [old]))
    XCTAssertFalse(FileManager.default.fileExists(atPath: holding(root, keys: current).path))
  }

  func testMigrationReplaysRecordedReceiptRatherThanRepublishingRemoval() async throws {
    let row = try await deleted(), old = try await row.fixture.content.storeKeys(label: "api", epoch: 1)
    _ = try await row.fixture.saved.arrivalW8Perform(.recordPublication(row.pending, row.receipt), lease: row.lease)
    let root = row.fixture.directory.appendingPathComponent("sealed-bin"), current = keys(2, root: 72)
    let migrated = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    try migrated.arrivalMigrate(to: current, historical: [old])
    XCTAssertEqual(try migrated.arrivalPending().first?.publicationReceipt, row.receipt)
    XCTAssertEqual(try migrated.arrivalPending().first?.entries, row.pending.entries)
  }

  func testMigrationCarriesAnEarlierEpochsPendingReceiptPastAnUnrelatedSlot() async throws {
    let row = try await deleted(), old = try await row.fixture.content.storeKeys(label: "api", epoch: 1)
    _ = try await row.fixture.saved.arrivalW8Perform(.recordPublication(row.pending, row.receipt), lease: row.lease)
    let root = row.fixture.directory.appendingPathComponent("sealed-bin")
    let middle = keys(2, root: 72), current = keys(3, root: 73)
    do {
      let independent = BackendProjectSecretFilesDeleteState(root: root, source: "api")
      independent.use(middle)
      try independent.remember(B3Fixture.record("unrelated synthetic value", id: "other"))
    }
    let reopened = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    try reopened.arrivalMigrate(to: current, historical: [old, middle])
    XCTAssertEqual(try reopened.arrivalPending().first?.publicationReceipt, row.receipt)
    XCTAssertEqual(try reopened.arrivalPending().first?.entries, row.pending.entries)
    XCTAssertEqual(try reopened.arrivalFind(recordId: row.original.identity.recordId, version: row.original.identity.versionId), row.original)
    XCTAssertNotNil(reopened.newest("other"))
    XCTAssertTrue(reopened.isDeleted(row.original.record.recordId))
    let removal = try XCTUnwrap(reopened.removal(row.original.record.recordId))
    try reopened.validate(removal)
    XCTAssertTrue(try reopened.matches(row.original.record, removal))
    let after = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    after.use(current)
    XCTAssertEqual(try after.arrivalPending().first?.publicationReceipt, row.receipt)
  }

  func testHistoricalProviderFailureStopsActivationBeforeFirstAdmission() async throws {
    let value = try await fixture(), original = try B3Fixture.logical(B3Fixture.record())
    _ = try await value.saved.arrivalMerge(original)
    let local = await value.local.read()
    let key = try XCTUnwrap(local)
    // Deliberately no archived epoch root: G59 must refuse, never mint a replacement original.
    await value.local.saveVerified(.init(subject: key.subject, deviceId: key.deviceId, epoch: 2, version: try .init(2),
      root: Data(repeating: 99, count: 32), recoveryPublicKey: key.recoveryPublicKey, acknowledged: true, recoveryWords: false))
    await refuse { _ = try await value.graph.activateArrivalOwners() }
    let kept = try snapshot(value.directory.appendingPathComponent("sealed-bin"), keys: try oldKeys(value))
    XCTAssertEqual(kept.arrivalOriginals?[original.record.recordId], [original])
  }

  // B3Fixture's first root is synthetic and fixed; derive its old slot without consulting the now-retired current key.
  private func oldKeys(_ value: B3Fixture) throws -> CloudSecretsStoreKeys {
    .init(epoch: 1,
      sharedKey: SymmetricKey(data: CloudSecretsCrypto.derive(value.root, salt: Data(), info: "TD-CLOUD-SHARED-ID-1\napi\n1")),
      local: SymmetricKey(data: CloudSecretsCrypto.derive(value.root, salt: Data(), info: "TD-CLOUD-DEVICE-HOLD-1\n\(B3Fixture.device)\napi\n1")))
  }

  private func graph(_ value: B3Fixture, stores: [any CloudSecretsLogicalStore]) throws -> BackendCloudSecretsGraph {
    let control = BackendCloudSecretsControl(send: { _, _, _, _ in throw CloudFailure.unavailable },
      registeredDevice: { _ in throw CloudFailure.unavailable })
    let recovery = CloudRecoveryCoordinator(subject: B3Fixture.subject, device: value.registration, keys: B3NoDeviceIO(),
      local: value.local, control: control, words: BackendCloudRecoveryMnemonic(), interaction: B3NoInteraction(),
      policy: value.policy, resetTicket: { throw CloudFailure.unavailable })
    let graph = try BackendCloudSecretsGraph(recovery: recovery, content: value.content, policy: value.policy,
      local: value.local, deviceId: B3Fixture.device, outbox: value.outbox, stores: stores,
      retainConflict: { try await value.custody.retain($0) }, known: nil, restoreLocalStores: {}, pause: { _ in })
    addTeardownBlock { await graph.seal() }
    return graph
  }
  private func adapter(_ store: any CloudSecretsLogicalStore, _ value: B3Fixture,
    policy: CloudSecretsPolicy? = nil) -> CloudSecretsLogicalAdapter {
    CloudSecretsLogicalAdapter(store: store, content: value.content, policy: policy ?? value.policy, deviceId: B3Fixture.device,
      keepConflicts: { try await value.outbox.enqueue($0, files: []) },
      retainIncomingConflict: { try await value.custody.retain($0) }, admissionLifetime: value.lifetime)
  }
  private func appRecord(_ source: String, text: String = "synthetic credential") -> CloudSecretRecord {
    .init(sourceId: source, recordId: "same-record-id", domain: CloudSecretsDomain.app.rawValue,
      payload: .init(.object([.init("value", .string(text))])))
  }

  func testGraphAdmitsActualGitHubFactoryAndRetainsVoiceInSameDomain() async throws {
    let value = try await fixture(), root = try scratch(), calls = G56Reads()
    let file = root.appendingPathComponent("github/auth.json")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try NativeRPCValue.object([.init("host", .string("github.com")), .init("token", .string("g56-synthetic-static-value")),
      .init("version", .number(1))]).encodedJSON().write(to: file)
    let authenticator = try BackendGitHubAuthenticator(dataDirectory: root, environment: [:], registration: .absent,
      http: G56HTTP(reads: calls), tools: G56Tools(reads: calls), resolveRepo: { _ in .null })
    try await authenticator.arrivalConfigureSource(lifetime: value.lifetime,
      stateRoot: root.appendingPathComponent("project-secret-files"), requireWriter: { try value.lifetime.check() },
      deleteGate: { true }, serviceClock: { 147 })
    let github = try await authenticator.arrivalLogicalSource(lifetime: value.lifetime)
    let voice = G56Records(source: "voice", directory: try scratch(), seed: [appRecord("voice")])
    let joined = try graph(value, stores: [voice, github])
    _ = try await joined.activateArrivalOwners()
    let parts = try await joined.arrivalOwners()
    let owners = parts.2
    XCTAssertEqual(Set(owners.map(\.sourceId)), ["github", "voice"])
    XCTAssertEqual(owners.filter { $0.domain == .app }.count, 2)
    XCTAssertTrue(github is any CloudSecretsOriginalStore)
    let records = try await github.capture()
    XCTAssertEqual(records.count, 1)
    XCTAssertEqual(records.first?.sourceId, "github")
    let networkOrCLI = await calls.count()
    XCTAssertEqual(networkOrCLI, 0)
    XCTAssertFalse(joined.notSaved.contains { $0.contains("GitHub") })
  }

  func testSameDomainSourcesRegisterOnceThroughOneActualDomainAdapter() async throws {
    let value = try await fixture(), voice = G56Records(source: "voice", directory: try scratch()), github = G56Records(source: "github", directory: try scratch())
    let outbox = B3Outbox()
    let registrar = BackendCloudSecretsRegistrar(outbox: outbox, adapters: [adapter(voice, value), adapter(github, value)])
    try await registrar.registerAll()
    try await registrar.registerAll()
    let counts = await outbox.registrations, routes = await outbox.adapters
    XCTAssertEqual(counts, ["voice": 1, "github": 1])
    let first = try XCTUnwrap(routes["voice"]), second = try XCTUnwrap(routes["github"])
    XCTAssertTrue((first as AnyObject) === (second as AnyObject))
    let joined = await registrar.joinedSources()
    XCTAssertEqual(joined, ["voice", "github"])
    await registrar.seal()
  }

  func testAmbiguousGitHubSourceCannotSilentlyReplaceAnOriginalOwner() async throws {
    let value = try await fixture()
    let first = G56Records(source: "github", directory: try scratch())
    let second = G56Records(source: "github", directory: try scratch())
    XCTAssertThrowsError(try graph(value, stores: [first, second])) { error in
      XCTAssertEqual(error as? CloudFailure, .idReused)
    }
    let firstReads = await first.captureCount(), secondReads = await second.captureCount()
    XCTAssertEqual(firstReads + secondReads, 0)
  }

  func testDomainRouterImportsOriginalOperationsWithoutSourceOrRevisionRewriting() async throws {
    let value = try await fixture()
    let voice = G56Records(source: "voice", directory: try scratch(), seed: [appRecord("voice", text: "first synthetic credential")])
    let github = G56Records(source: "github", directory: try scratch(), seed: [appRecord("github", text: "second synthetic credential")])
    let sender = try BackendCloudSecretsDomainRouter([adapter(voice, value), adapter(github, value)])
    let cut = CloudSnapshotCut(snapshotId: UUID().uuidString.lowercased(), at: 147, watermarks: [:])
    let source = try await sender.snapshot(cut: cut)
    XCTAssertEqual(Set(source.operations.map { $0.source.sourceId }), ["voice", "github"])
    let targetVoice = G56Records(source: "voice", directory: try scratch()), targetGitHub = G56Records(source: "github", directory: try scratch())
    let receiver = try BackendCloudSecretsDomainRouter([adapter(targetVoice, value), adapter(targetGitHub, value)])
    let prepared = try await receiver.validateIncoming(source.operations, files: source.files)
    let receipt = try await receiver.applyPrepared(prepared, origin: .init(deviceId: B3Fixture.device, sequence: try .init(7), committedAt: 150))
    let verified = try await receiver.verify(receipt)
    let replay = try await receiver.verify(receipt)
    XCTAssertEqual(replay, verified)
    let receivedVoice = await targetVoice.operations(), receivedGitHub = await targetGitHub.operations()
    XCTAssertEqual(receivedVoice, source.operations.filter { $0.source.sourceId == "voice" })
    XCTAssertEqual(receivedGitHub, source.operations.filter { $0.source.sourceId == "github" })
    XCTAssertTrue(verified.verified)
    XCTAssertEqual(verified.counts.records, 2)
    XCTAssertEqual(verified.counts.domains, 1)
    await sender.seal(); await receiver.seal()
  }

  func testTrueZeroAndFailedInventoryStayDifferentThroughSharedDomain() async throws {
    let value = try await fixture(), voice = G56Records(source: "voice", directory: try scratch()), github = G56Records(source: "github", directory: try scratch())
    let router = try BackendCloudSecretsDomainRouter([adapter(voice, value), adapter(github, value)])
    let zero = try await router.sourceInventory()
    XCTAssertEqual(zero.count, 2)
    XCTAssertTrue(zero.allSatisfy { $0.complete && $0.items == 0 })
    // Rule (Asad via Decker, 27 Nov): a failed read stays a FAILURE for that source, never an empty row, while the
    // other sources of the domain go on (one unavailable app does not block the rest). Was: the whole pass threw.
    await github.failCapture()
    let failed = try await router.sourceInventory()
    XCTAssertEqual(failed.count, 2)
    let gitHubRow = try XCTUnwrap(failed.first { $0.sourceId == "github" })
    XCTAssertFalse(gitHubRow.complete)
    XCTAssertFalse(gitHubRow.blockedReasons.isEmpty)
    XCTAssertTrue(failed.first { $0.sourceId == "voice" }.map { $0.complete && $0.items == 0 } == true)
    XCTAssertNotEqual(gitHubRow, zero.first { $0.sourceId == "github" })
    await router.seal()
  }

  func testIncompleteInventoryIsNotReportedAsCompleteZero() async throws {
    let value = try await fixture()
    let large = appRecord("github", text: String(repeating: "x", count: CloudWire.maximumRecordPayloadBytes + 1))
    let github = G56Records(source: "github", directory: try scratch(), seed: [large])
    let voice = G56Records(source: "voice", directory: try scratch())
    let router = try BackendCloudSecretsDomainRouter([adapter(voice, value), adapter(github, value)])
    let inventory = try await router.sourceInventory()
    let row = try XCTUnwrap(inventory.first { $0.sourceId == "github" })
    XCTAssertFalse(row.complete)
    XCTAssertFalse(row.blockedReasons.isEmpty)
    XCTAssertEqual(inventory.first { $0.sourceId == "voice" }?.complete, true)
    await router.seal()
  }

  func testOffAndFreePolicyRefuseBeforeActualSourceCapture() async throws {
    // Expanded: Cloud off, legacy/no Cloud capability, and free/no storage entitlement.
    let gates: [CloudGate] = [
      .init(features: [], storageEntitled: true, expiresAt: 1_900_000_000_000),
      .init(features: ["relay"], storageEntitled: true, expiresAt: 1_900_000_000_000),
      .init(features: ["cloud"], storageEntitled: false, expiresAt: 1_900_000_000_000)
    ]
    for gate in gates {
      let value = try await fixture(), source = G56Records(source: "github", directory: try scratch())
      let policy = CloudSecretsPolicy(capabilities: { gate }, now: { 1_800_000_000_000 })
      let router = try BackendCloudSecretsDomainRouter([adapter(source, value, policy: policy)])
      // Per-source failure rule (see testTrueZeroAndFailedInventoryStayDifferentThroughSharedDomain): the refused source
      // reports itself as not readable, never as complete, and is never captured.
      let refused = try await router.sourceInventory()
      XCTAssertEqual(refused.count, 1)
      XCTAssertTrue(refused.allSatisfy { !$0.complete && !$0.blockedReasons.isEmpty })
      let captures = await source.captureCount()
      XCTAssertEqual(captures, 0)
      await router.seal()
    }
  }

  func testAbsentAndWrongDomainSourcesAreInertAtAdmission() async throws {
    let wrong = G56Records(source: "github", directory: try scratch(), domain: .apiKey)
    XCTAssertTrue(BackendCloudSecretsLean.admitted([]).isEmpty)
    XCTAssertTrue(BackendCloudSecretsLean.admitted([wrong]).isEmpty)
    let reads = await wrong.captureCount()
    XCTAssertEqual(reads, 0)
  }

  func testCoverageProviderTracksBrowserAdmissionOnTheRetainedGraph() async throws {
    let value = try await fixture()
    // Activation binds G58's live coverage reader, without a second status owner.
    _ = try await value.graph.activateArrivalOwners()
    let before = try await value.graph.tools.invoke("cloud.secrets", arguments: .init(.object([.init("action", .string("status"))])))
    let browserLine = BackendCloudSecretsLeanCoverage.reason(BackendCloudBrowserPasswordsDomain.source)
    XCTAssertTrue(before.raw["notSaved"].elements?.contains(.string(browserLine)) == true)
    let (_, browser) = value.browser()
    try await value.graph.admitBrowser(browser, lifetime: value.lifetime)
    let after = try await value.graph.tools.invoke("cloud.secrets", arguments: .init(.object([.init("action", .string("status"))])))
    XCTAssertFalse(after.raw["notSaved"].elements?.contains(.string(browserLine)) == true)
    XCTAssertTrue(value.graph.sourceIds.contains(BackendCloudBrowserPasswordsDomain.source))
  }

  func testDomainObservationCancellationDrainsAllChildStreams() async throws {
    let value = try await fixture(), reads = G56Reads()
    let voice = G56Records(source: "voice", directory: try scratch()), github = G56Records(source: "github", directory: try scratch())
    let router = try BackendCloudSecretsDomainRouter([adapter(voice, value), adapter(github, value)])
    let stream = await router.changes(after: nil)
    let consumer = Task {
      do { for try await _ in stream { } } catch { }
      await reads.hit()
    }
    await router.seal()
    await consumer.value
    let completed = await reads.count()
    XCTAssertEqual(completed, 1)
    await refuse { _ = try await router.sourceInventory() }
  }

  func testEndingOneGraphSubscriptionDoesNotEndTheNewerSubscription() async throws {
    let value = try await fixture()
    let first = try await value.graph.arrivalSubscription()
    let second = try await value.graph.arrivalSubscription()
    await value.graph.endArrivalSubscription(first.id)
    var old = first.events.makeAsyncIterator()
    let oldEnd = await old.next()
    XCTAssertNil(oldEnd)
    await value.graph.seal()
    var newer = second.events.makeAsyncIterator()
    let newerEnd = await newer.next()
    XCTAssertNil(newerEnd)
  }

  func testNoAIBinReadReachesManualOwnersOrHistory() async throws {
    let reads = G56Reads()
    let owner = BackendArrivalW8Delete(subject: B3Fixture.subject.sub, deviceId: B3Fixture.device,
      lifetime: CloudArrivalWriteLifetime(), ports: .init(check: {}, syncEnabled: { _ in true }, mark: { _, _ in nil },
        target: { _ in nil }, owners: { [:] }, manuals: { await reads.hit(); return [] },
        history: { _, _ in await reads.hit(); throw CloudFailure.unavailable },
        publish: { _, _ in await reads.hit(); throw CloudFailure.unavailable }, sourceChanged: { _ in }, macName: { _ in "Fixture computer" }))
    // Expanded: current contents, original open and retained-group read through the existing AI boundary.
    for operation in 0..<3 {
      do {
        switch operation {
        case 0: _ = try await owner.contents(allowBin: false)
        case 1: _ = try await owner.open("sealed-item", version: nil, allowBin: false)
        default: _ = try await owner.retainedGroups(projectId: nil, allowBin: false)
        }
        XCTFail("AI acquired a manual capability")
      } catch BackendArrivalW8Delete.Failure.manualOnly { }
    }
    let count = await reads.count()
    XCTAssertEqual(count, 0)
  }
}

/// Synthetic format owner. Real scratch file commits check the same synchronous lifetime helper
/// as production logical writers; this supplier is never installed in a production graph.
private actor G56Records: CloudSecretsOriginalStore {
  nonisolated let sourceId: String
  nonisolated let inventoryRow = "I13"
  nonisolated let domain: CloudSecretsDomain
  private let directory: URL
  private var records: [CloudSecretRecord]
  private var imports: [CloudOperation] = []
  private var captures = 0, merges = 0
  private var captureFailed = false
  private var validation: B3Barrier?
  init(source: String, directory: URL, domain: CloudSecretsDomain = .app, seed: [CloudSecretRecord] = []) {
    sourceId = source; self.directory = directory; self.domain = domain; records = seed
  }
  func capture() throws -> [CloudSecretRecord] {
    captures += 1
    if captureFailed { throw CloudFailure.unavailable }
    return records
  }
  private func check(_ record: CloudSecretRecord) throws {
    guard record.sourceId == sourceId, record.domain == domain.rawValue else { throw CloudFailure.invalidRequest }
  }
  func validate(_ record: CloudSecretRecord) async throws {
    if let validation { await validation.arrive() }
    try check(record)
  }
  func merge(_ record: CloudSecretRecord) throws -> CloudApplyStatus {
    try commit(record, operation: nil)
  }
  func mergeOriginal(_ record: CloudSecretRecord, operation: CloudOperation, origin: CloudImportOrigin,
    version: String?, removalGroup: String?, epoch: Int) throws -> CloudApplyStatus {
    try check(record)
    guard operation.source.sourceId == sourceId, operation.entityId == record.recordId, epoch > 0 else { throw CloudFailure.invalidRequest }
    return try commit(record, operation: operation)
  }
  private func commit(_ record: CloudSecretRecord, operation: CloudOperation?) throws -> CloudApplyStatus {
    try BackendArrivalW3Keys.withCurrentOwnerMutation {
      try check(record)
      if let old = records.first(where: { $0.recordId == record.recordId }), old != record { return .keptBoth }
      let next = records.filter { $0.recordId != record.recordId } + [record]
      let bytes = try CloudWire.canonical(next)
      try BackendAccountFiles.writeAtomic(bytes, to: directory.appendingPathComponent("values.json"))
      guard try BackendAccountFiles.boundedRead(directory.appendingPathComponent("values.json"), maximum: Int.max) == bytes else {
        throw CloudFailure.checksumMismatch
      }
      if let operation {
        let originals = imports + [operation]
        try BackendAccountFiles.writeAtomic(CloudWire.canonical(originals), to: directory.appendingPathComponent("originals.json"))
        imports = originals
      }
      records = next; merges += 1
      return .applied
    }
  }
  func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) throws -> Bool {
    if outcome == .keptBoth { return records.contains { $0.recordId == record.recordId } }
    guard let data = try BackendAccountFiles.boundedRead(directory.appendingPathComponent("values.json"), maximum: Int.max) else { return false }
    return try JSONDecoder().decode([CloudSecretRecord].self, from: data).contains(record)
  }
  func suspendValidation(_ barrier: B3Barrier) { validation = barrier }
  func failCapture() { captureFailed = true }
  func operations() -> [CloudOperation] { imports }
  func captureCount() -> Int { captures }
  func mergeCount() -> Int { merges }
}
private actor G56Reads {
  private var hits = 0
  func hit() { hits += 1 }
  func count() -> Int { hits }
}
private struct G56HTTP: BackendGitHubHTTPFetching {
  let reads: G56Reads
  func fetch(url: String, method: String, headers: [String: String], body: String?, timeoutMilliseconds: Int) async throws -> BackendGitHubHTTPResponse {
    await reads.hit()
    throw CloudFailure.unavailable
  }
}
private struct G56Tools: BackendGitHubToolRunning {
  let reads: G56Reads
  func run(tool: String, arguments: [String], cwd: String?, environment: [String: String], timeoutMilliseconds: Int, maximumBytes: Int) async throws -> BackendGitOutcome {
    await reads.hit()
    throw CloudFailure.unavailable
  }
}
