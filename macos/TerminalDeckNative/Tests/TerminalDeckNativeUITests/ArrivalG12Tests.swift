import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// WRITE-ONLY. Scratch stores and injected service/writer ports exercise the real G12 adapter.
/// These methods have not been compiled or executed by this lane.
@Suite(.serialized)
struct ArrivalG12Tests {
  private static let subject = "12121212-1212-4212-8212-121212121212"
  private static let device = "34343434-3434-4434-8434-343434343434"
  private static let other = "56565656-5656-4656-8656-565656565656"
  private static let key = Data(repeating: 73, count: 32)
  private static let now: Int64 = 1_800_000_000_000

  @Test func activeAdapterUsesTheRetainedBackupLedgerAndActualKeeper() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let captured = try await f.snapshot()
    let graph = await f.actions.arrivalB2RetainedOwners()
    #expect(graph.ledger === f.retained.ledger)
    try await f.admit(captured)
    let access = try await f.owner.manualAccess()
    let rows = try await access.contents()
    #expect(rows.count == 1)
    #expect(rows[0].deleteItems.first?.kind == "code")
    let reopened = try BackendArrivalCodeCustody(keeper: f.keeper, subject: Self.subject)
    let records = try reopened.all(BackendArrivalCodeCustody.Record.self, category: "record", keys: Self.keys())
    #expect(records.first?.head == captured.entry)
    #expect(f.control.read { $0.networkOrGitCalls } == 0)
  }

  @Test func currentAndCausalLoserRemainRecoverableAfterAcceptedDeleteAndRestart() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let older = try await f.snapshot(bytes: Data("older unfinished code".utf8))
    let latest = try await f.snapshot(bytes: Data("latest unpushed code".utf8), stamp: Self.now + 1)
    try await f.admit(older)
    try await f.owner.retainOriginal(latest.entry, material: latest.original)
    let conflict = ArrivalGitRestoreWorkingConflict(path: try #require(older.file.path),
      existing: f.root.appendingPathComponent("unused-local"), arriving: f.root.appendingPathComponent("unused-incoming"),
      local: .init(modifiedNanoseconds: older.file.modifiedNanoseconds, originDeviceId: older.file.deviceId, versionId: older.file.versionId),
      incoming: .init(modifiedNanoseconds: latest.file.modifiedNanoseconds, originDeviceId: latest.file.deviceId, versionId: latest.file.versionId))
    try await f.owner.retainConflict(conflict)
    try await f.admit(latest)
    let deletion = try await f.delete([latest])
    #expect(!f.writer.copyExists(latest.entry))
    await f.owner.stop()
    let reopened = try await f.reopened()
    let access = try await reopened.owner.manualAccess()
    let id = BackendArrivalW8Delete.identity(latest.entry)
    let previous = try await access.open(id, older.entry.versionId)
    let current = try await access.open(id, latest.entry.versionId)
    #expect(previous == older.manifest)
    #expect(current == latest.manifest)
    let bytes = try await reopened.owner.readManualMember(id, version: older.entry.versionId,
      entryId: older.file.entryId, offset: 0, maximumBytes: 4096, allowBin: true)
    #expect(bytes == Data("older unfinished code".utf8))
    #expect(try await reopened.owner.binGroups().first?.id == deletion.pending.intent.group)
  }

  @Test func pendingPublicationPinsOriginalsAndDoesNotRemoveBeforeAcceptance() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    try await f.admit(snapshot)
    let pending = try await f.prepareDelete([snapshot])
    #expect(f.writer.copyExists(snapshot.entry))
    #expect(f.control.read { $0.removals } == 0)
    await f.owner.stop()
    let reopened = try await f.reopened()
    guard case .pending(let rows) = try await reopened.owner.arrivalW8Perform(.pending, lease: reopened.owner.lease) else {
      Issue.record("The actual keeper did not return pending actions")
      return
    }
    #expect(rows == [pending])
    #expect(rows[0].publicationReceipt == nil)
    let custody = try BackendArrivalCodeCustody(keeper: reopened.keeper, subject: Self.subject)
    #expect(try reopened.keeper.bin(itemKey: custody.itemKey(snapshot.entry))?.keptUntil == Int64.max)
  }

  @Test func recordingAnAcceptedReceiptStillWaitsForVerifiedPublicationBeforeRemoval() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    try await f.admit(snapshot)
    let pending = try await f.prepareDelete([snapshot])
    let signed = try await f.publishIndex(pending.entries, intent: pending.intent)
    _ = try await f.owner.arrivalW8Perform(.recordPublication(pending, signed.receipt), lease: f.owner.lease)
    #expect(f.writer.copyExists(snapshot.entry))
    #expect(f.control.read { $0.removals } == 0)
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) {
      _ = try await f.owner.arrivalW8Perform(.published(pending, signed.receipt), lease: f.owner.lease)
    }
    #expect(f.writer.copyExists(snapshot.entry))
  }

  @Test func legacyReceiveWithoutAuthenticatedTimeRefusesBeforePhysicalWriter() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    try await f.admit(snapshot)
    let pending = try Self.pending([snapshot.entry])
    let intent = try BackendArrivalW8Delete.intent(pending.entries[0])
    let before = f.control.read { $0.reservations }
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) {
      _ = try await f.owner.arrivalW8Perform(.remove(pending.entries[0], intent), lease: f.owner.lease)
    }
    #expect(f.control.read { $0.reservations } == before)
    #expect(f.writer.copyExists(snapshot.entry))
  }

  @Test func anotherActionsReceiptCannotPoisonDurablePendingWork() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    try await f.admit(snapshot)
    let pending = try await f.prepareDelete([snapshot])
    let unrelated = try await f.publishIndex([snapshot.entry])
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) {
      _ = try await f.owner.arrivalW8Perform(.recordPublication(pending, unrelated.receipt), lease: f.owner.lease)
    }
    guard case .pending(let rows) = try await f.owner.arrivalW8Perform(.pending, lease: f.owner.lease) else {
      Issue.record("Pending receipt lookup disappeared")
      return
    }
    #expect(rows.count == 1)
    #expect(rows[0].publicationReceipt == nil)
    #expect(f.writer.copyExists(snapshot.entry))
  }

  @Test func lostOwnerAcknowledgementReplaysAfterReopeningWithoutAnotherRemoval() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    try await f.admit(snapshot)
    let pending = try await f.prepareDelete([snapshot])
    let signed = try await f.publishIndex(pending.entries, intent: pending.intent)
    f.control.update { $0.failAcknowledgement = true }
    await #expect(throws: Failure.injected) { try await f.finalize(pending, signed: signed) }
    #expect(!f.writer.copyExists(snapshot.entry))
    #expect(f.control.read { $0.removals } == 1)
    await f.owner.stop()
    f.control.update { $0.failAcknowledgement = false }
    let reopened = try await f.reopened()
    try await reopened.finalize(pending, signed: signed)
    #expect(f.control.read { $0.removals } == 1)
    guard case .pending(let rows) = try await reopened.owner.arrivalW8Perform(.pending, lease: reopened.owner.lease) else {
      Issue.record("Missing pending answer")
      return
    }
    #expect(rows.isEmpty)
  }

  @Test func wrongAccountLeaseRefusesBeforeKeyOrContentAccess() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let before = f.control.read { ($0.keyReads, $0.rangeReads, $0.reservations) }
    let foreign = BackendArrivalW8Delete.Lease(account: .init(), attachment: .init())
    await #expect(throws: ArrivalFailure.identityMismatch) {
      _ = try await f.owner.arrivalW8Perform(.pending, lease: foreign)
    }
    let after = f.control.read { ($0.keyReads, $0.rangeReads, $0.reservations) }
    #expect(before.0 == after.0 && before.1 == after.1 && before.2 == after.2)
  }

  @Test func staleExpectedOriginalCannotRemoveANewerCurrentHead() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let old = try await f.snapshot(), new = try await f.snapshot(parents: [old.entry.versionId])
    try await f.admit(old)
    try await f.admit(new)
    let item = try #require(try await f.owner.arrivalW8Item(old.entry))
    await #expect(throws: BackendArrivalCodeKeeper.Failure.changed) {
      _ = try await f.owner.arrivalW8Perform(.delete([item], [old.entry], .everywhere, Self.actor()), lease: f.owner.lease)
    }
    #expect(f.control.read { $0.removals } == 0)
    #expect(f.writer.copyExists(new.entry))
  }

  @Test(arguments: [false, true])
  func noBinAccessRefusesBeforeKeysContentAndHistory(memberRoute: Bool) async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let before = f.control.read { ($0.keyReads, $0.rangeReads, $0.historyReads) }
    if memberRoute {
      await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) {
        _ = try await f.owner.readManualMember("unknown", version: "unknown", entryId: "unknown",
          offset: 0, maximumBytes: 1, allowBin: false)
      }
    } else {
      await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) {
        _ = try await f.owner.manualAccess(allowBin: false)
      }
    }
    let after = f.control.read { ($0.keyReads, $0.rangeReads, $0.historyReads) }
    #expect(before.0 == after.0 && before.1 == after.1 && before.2 == after.2)
  }

  @Test func neverLocalVerifiedOriginalRestoresItsBytesAndUnionsAFreshUnrelatedHead() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let original = try await f.snapshot(bytes: Data("never installed here".utf8))
    try await f.owner.retainOriginal(original.entry, material: original.original)
    let originalIndex = try await f.publishIndex([original.entry])
    try await f.owner.acceptCatalog(originalIndex.index)
    let pending = try Self.pending([original.entry])
    let deletion = try await f.publishIndex(pending.entries, intent: pending.intent)
    try await f.owner.acceptCatalog(deletion.index)
    let removed = pending.entries[0]
    _ = try await f.owner.arrivalW8Perform(.removeVerified(removed, BackendArrivalW8Delete.intent(removed),
      deletion.receipt.generation, deletion.receipt.committedAt), lease: f.owner.lease)
    let unrelated = try await f.snapshot(repo: "unrelated")
    _ = try await f.publishIndex(pending.entries + [unrelated.entry])
    let items = try await f.owner.putBackGroup(pending.intent.group)
    #expect(items.count == 1)
    let head = try #require(f.control.read { $0.latest })
    #expect(head.entries.contains(unrelated.entry))
    let restored = try #require(head.entries.first { $0.recordId == original.entry.recordId && $0.removed == nil })
    #expect(restored.versionId != original.entry.versionId)
    #expect(restored.parents.contains(removed.versionId))
    #expect(restored.parents.contains(original.entry.versionId))
    #expect(try f.writer.open(restored) == original.manifest)
    #expect(f.control.read { $0.registrations } > 0)
  }

  @Test func manualUseVersionAuthorsAndRegistersAFreshManifestWithoutChangingOriginalBytes() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let first = try await f.snapshot(bytes: Data("first body".utf8))
    let second = try await f.snapshot(parents: [first.entry.versionId], bytes: Data("second body".utf8))
    try await f.admit(first)
    try await f.admit(second)
    _ = try await f.publishIndex([second.entry])
    let access = try await f.owner.manualAccess()
    try await access.useVersion(BackendArrivalW8Delete.identity(first.entry), first.entry.versionId)
    let latest = try #require(f.control.read { $0.latest })
    let authored = try #require(latest.entries.first { $0.recordId == first.entry.recordId && $0.versionId != second.entry.versionId })
    #expect(authored.parents.contains(first.entry.versionId))
    #expect(authored.parents.contains(second.entry.versionId))
    let snapshot = try await f.ranges.snapshot(authored)
    #expect(try await f.ranges.read(snapshot.file.original, 0, 100) == Data("first body".utf8))
    #expect(try await access.open(BackendArrivalW8Delete.identity(first.entry), first.entry.versionId) == first.manifest)
  }

  @Test func putBackCannotOverwriteAnInterveningLiveRevision() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let original = try await f.snapshot()
    try await f.admit(original)
    let deleted = try await f.delete([original])
    let newer = try await f.snapshot(parents: [original.entry.versionId])
    _ = try await f.publishIndex([newer.entry])
    await #expect(throws: BackendArrivalCodeKeeper.Failure.changed) {
      _ = try await f.owner.putBackGroup(deleted.pending.intent.group)
    }
    #expect(f.control.read { $0.applies } == 0)
  }

  @Test func interruptedRestoreReplaysTheSameAuthoredRevisionFromDurableCustody() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let original = try await f.snapshot()
    try await f.admit(original)
    let deleted = try await f.delete([original])
    f.control.update { $0.failApplyReadback = true }
    await #expect(throws: Failure.injected) { _ = try await f.owner.putBackGroup(deleted.pending.intent.group) }
    let first = try #require(f.control.read { $0.authored.first?.value.first?.entry })
    await f.owner.stop()
    f.control.update { $0.failApplyReadback = false }
    let reopened = try await f.reopened()
    try await reopened.owner.resumeRestorations()
    let latest = try #require(f.control.read { $0.latest })
    #expect(latest.entries.contains(first))
    #expect(f.control.read { $0.authored.count } == 1)
    #expect(f.control.read { $0.restages } == 1)
    #expect(try f.writer.open(first) == original.manifest)
  }

  @Test func verifiedRemoteRemovalRequiresItsOriginalSignedGenerationBeforeEffects() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let original = try await f.snapshot()
    try await f.admit(original)
    let pending = try Self.pending([original.entry])
    let signed = try await f.publishIndex(pending.entries, intent: pending.intent)
    let entry = pending.entries[0], intent = try BackendArrivalW8Delete.intent(entry)
    await #expect(throws: BackendArrivalCodeKeeper.Failure.invalidReceipt) {
      _ = try await f.owner.arrivalW8Perform(.removeVerified(entry, intent, signed.receipt.generation, signed.receipt.committedAt), lease: f.owner.lease)
    }
    try await f.owner.acceptCatalog(signed.index)
    _ = try await f.owner.arrivalW8Perform(.removeVerified(entry, intent, signed.receipt.generation, signed.receipt.committedAt), lease: f.owner.lease)
    #expect(!f.writer.copyExists(original.entry))
  }

  @Test func aLaterCatalogCannotResetTheOriginalRemovalDeadline() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let original = try await f.snapshot()
    try await f.admit(original)
    let pending = try Self.pending([original.entry])
    let deletion = try await f.publishIndex(pending.entries, intent: pending.intent)
    try await f.owner.acceptCatalog(deletion.index)
    let later = try await f.publishIndex(pending.entries, committedAt: Self.now + 1000)
    try await f.owner.acceptCatalog(later.index)
    let removed = pending.entries[0]
    await #expect(throws: BackendArrivalCodeKeeper.Failure.invalidReceipt) {
      _ = try await f.owner.arrivalW8Perform(.removeVerified(removed, BackendArrivalW8Delete.intent(removed),
        later.receipt.generation, later.receipt.committedAt), lease: f.owner.lease)
    }
    #expect(f.control.read { $0.removals } == 0)
  }

  @Test func missingNestedMemberCustodyNeverAdmitsAManifestOnlyRecovery() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    try await f.ranges.omitMember(snapshot.entry.versionId)
    await #expect(throws: BackendArrivalCodeKeeper.Failure.incompleteMembers) {
      try await f.owner.retainOriginal(snapshot.entry, material: snapshot.original)
    }
    let custody = try BackendArrivalCodeCustody(keeper: f.keeper, subject: Self.subject)
    #expect(try custody.record(snapshot.entry, keys: Self.keys()) == nil)
  }

  @Test func corruptedRetainedMemberRefusesDeleteAndPreservesTheLiveCopy() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    try await f.admit(snapshot)
    try await f.ranges.corrupt(snapshot.file.original)
    await #expect(throws: (any Error).self) { _ = try await f.prepareDelete([snapshot]) }
    #expect(f.writer.copyExists(snapshot.entry))
    #expect(f.control.read { $0.removals } == 0)
  }

  @Test func identicalBytesWithADifferentOriginalHandleCannotReplaceAnAdmittedIdentity() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    try await f.admit(snapshot)
    let other = try await f.ranges.put(snapshot.manifest)
    await #expect(throws: BackendArrivalCodeKeeper.Failure.invalidOriginal) {
      try await f.owner.retainOriginal(snapshot.entry, material: other)
    }
    #expect(f.writer.copyExists(snapshot.entry))
  }

  @Test(arguments: [ReadFault.short, .oversize])
  func boundedReaderFailuresDoNotBecomeSuccessfulOriginals(_ fault: ReadFault) async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    await f.ranges.setReadFault(fault)
    await #expect(throws: (any Error).self) { try await f.owner.retainOriginal(snapshot.entry, material: snapshot.original) }
    #expect(f.control.read { $0.reservations } == 0)
  }

  @Test func failedReceiveAbandonsOnlyItsOwnStageAndKeepsAForeignHandle() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    let other = try await f.ranges.begin(snapshot.original)
    await #expect(throws: BackendArrivalCodeKeeper.Failure.invalidOriginal) {
      try await f.owner.receiveOriginal(snapshot.entry, original: snapshot.original) { _, _ in Data() }
    }
    #expect(await f.ranges.stageIds() == [other])
    #expect(f.control.read { $0.abandons } == 1)
  }

  @Test func stoppingAnInflightStageCancelsAndDrainsItWithoutDrainingTheSharedOwner() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    let foreign = try await f.ranges.begin(snapshot.original)
    let gate = Gate()
    let transfer = Task {
      try await f.owner.receiveOriginal(snapshot.entry, original: snapshot.original) { _, _ in
        await gate.enter()
        try Task.checkCancellation()
        return Data()
      }
    }
    await gate.waitUntilEntered()
    let stop = Task { await f.owner.stop() }
    await gate.release()
    await stop.value
    await #expect(throws: (any Error).self) { try await transfer.value }
    try await f.owner.drain()
    #expect(await f.ranges.stageIds() == [foreign])
    #expect(await f.owner.drainFailures() == 0)
  }

  @Test(arguments: [false, true])
  func accountAndAttachmentRevocationReachTheFinalSynchronousCommit(revokeAccount: Bool) async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    try await f.owner.retainOriginal(snapshot.entry, material: snapshot.original)
    let attachment = CloudArrivalWriteLifetime()
    let loan = BackendArrivalW8Delete.Lease(account: f.account, attachment: attachment)
    f.control.update { $0.beforeCommit = { (revokeAccount ? f.account : attachment).invalidate() } }
    await #expect(throws: CancellationError.self) {
      _ = try await f.owner.arrivalW8Perform(.catalog([snapshot.entry]), lease: loan)
    }
    let custody = try BackendArrivalCodeCustody(keeper: f.keeper, subject: Self.subject)
    #expect(try custody.record(snapshot.entry, keys: Self.keys())?.head == nil)
    #expect(f.control.read { $0.removals + $0.applies } == 0)
  }

  @Test func finalGrantRevocationRefusesWithoutWideningAuthorityOrMutatingBytes() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    try await f.admit(snapshot)
    let permission = Permission()
    let loan = BackendArrivalW8Delete.Lease(account: f.account, attachment: .init(), allowed: { _ in permission.allowed() })
    f.control.update { $0.beforeCommit = { permission.revoke() } }
    let item = try #require(try await f.owner.arrivalW8Item(snapshot.entry))
    await #expect(throws: BackendArrivalW8Delete.Failure.changed) {
      _ = try await f.owner.arrivalW8Perform(.delete([item], [snapshot.entry], .everywhere, Self.actor()), lease: loan)
    }
    #expect(f.writer.copyExists(snapshot.entry))
    #expect(f.control.read { $0.removals } == 0)
  }

  @Test(arguments: [CloudLocalMark.notOnThisMac, .onlyOnThisMac])
  func lastingMarksSurviveNewCatalogAndBringBackOnlyClearsTheLocalMark(_ mark: CloudLocalMark) async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let old = try await f.snapshot(), newer = try await f.snapshot(parents: [old.entry.versionId])
    try await f.admit(old)
    let custody = try BackendArrivalCodeCustody(keeper: f.keeper, subject: Self.subject)
    try custody.marks.putMark(.init(place: custody.itemKey(old.entry), mark: mark, at: Self.now))
    try await f.owner.retainOriginal(newer.entry, material: newer.original)
    _ = try await f.owner.arrivalW8Perform(.catalog([newer.entry]), lease: f.owner.lease)
    #expect(try await f.owner.arrivalW8Mark(newer.entry, lease: f.owner.lease)?.mark == mark)
    let item = try #require(try await f.owner.arrivalW8Item(newer.entry))
    _ = try await f.owner.bringBack([item], to: mark == .notOnThisMac ? .thisMac : .cloud)
    #expect(try await f.owner.arrivalW8Mark(newer.entry, lease: f.owner.lease) == nil)
    #expect(f.control.read { $0.removals + $0.applies } == 0)
  }

  @Test func trueZeroCatalogDoesNotTurnKnownMaterialIntoDeleteIntent() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let original = try await f.snapshot()
    try await f.admit(original)
    let empty = try await f.publishIndex([])
    try await f.owner.acceptCatalog(empty.index)
    _ = try await f.owner.arrivalW8Perform(.catalog([]), lease: f.owner.lease)
    let access = try await f.owner.manualAccess()
    #expect(try await access.contents().count == 1)
    #expect(f.writer.copyExists(original.entry))
    #expect(f.control.read { $0.removals } == 0)
  }

  @Test func incompleteAuthenticatedInventoryRefusesAndPreservesTheLastHead() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let original = try await f.snapshot()
    try await f.admit(original)
    let incomplete = try await Self.signed([], generation: 30, complete: false)
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) { try await f.owner.acceptCatalog(incomplete.index) }
    #expect(f.writer.copyExists(original.entry))
    #expect(f.control.read { $0.removals } == 0)
  }

  @Test func failedFreshInventoryCannotBeInterpretedAsAnEmptyHeadForRestore() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let original = try await f.snapshot()
    try await f.admit(original)
    let deletion = try await f.delete([original])
    f.control.update { $0.failFresh = true }
    await #expect(throws: Failure.injected) { _ = try await f.owner.putBackGroup(deletion.pending.intent.group) }
    #expect(f.control.read { $0.applies } == 0)
    #expect(try await f.owner.binGroups().count == 1)
  }

  @Test func currentMaterialNeverExpiresAndExpiredLoserReferencesCanRetire() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let old = try await f.snapshot(), newest = try await f.snapshot(parents: [old.entry.versionId])
    try await f.admit(old)
    try await f.admit(newest)
    f.control.update { $0.now = Self.now + CloudBinGroup.retentionMilliseconds + 1 }
    try await f.owner.retireExpiredVersions()
    let access = try await f.owner.manualAccess()
    let rows = try await access.contents()
    #expect(rows.count == 1 && rows[0].versions.isEmpty)
    #expect(try await access.open(BackendArrivalW8Delete.identity(newest.entry), nil) == newest.manifest)
    await #expect(throws: BackendArrivalCodeKeeper.Failure.changed) {
      _ = try await access.open(BackendArrivalW8Delete.identity(old.entry), old.entry.versionId)
    }
  }

  @Test func manualPurgeCannotDeleteCurrentOrPendingRecoveryReferences() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let original = try await f.snapshot()
    try await f.admit(original)
    let item = try #require(try await f.owner.arrivalW8Item(original.entry))
    _ = try await f.prepareDelete([original])
    await #expect(throws: BackendArrivalCodeKeeper.Failure.changed) { try await f.owner.deleteForGood([item]) }
    #expect(f.writer.copyExists(original.entry))
    let custody = try BackendArrivalCodeCustody(keeper: f.keeper, subject: Self.subject)
    #expect(try custody.material(original.entry, keys: Self.keys()).entry == original.entry)
  }

  @Test func protectedCustodyAndKeeperReferencesDoNotContainRawCode() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let sentinel = Data("g12-private-history-material-never-plaintext".utf8)
    let snapshot = try await f.snapshot(bytes: sentinel)
    try await f.admit(snapshot)
    let enumerator = try #require(FileManager.default.enumerator(at: f.keeper.root, includingPropertiesForKeys: [.isRegularFileKey]))
    while let file = enumerator.nextObject() as? URL {
      if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
        #expect(try Data(contentsOf: file).range(of: sentinel) == nil)
      }
    }
  }

  @Test(arguments: [false, true])
  func retainedMetadataIsBoundToItsSubjectAndHistoricalEpoch(wrongSubject: Bool) async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    try await f.admit(snapshot)
    if wrongSubject {
      let other = try BackendArrivalCodeCustody(keeper: f.keeper, subject: Self.other)
      #expect(try other.all(BackendArrivalCodeCustody.Record.self, category: "record", keys: Self.keys()).isEmpty)
    } else {
      let custody = try BackendArrivalCodeCustody(keeper: f.keeper, subject: Self.subject)
      #expect(throws: (any Error).self) {
        _ = try custody.record(snapshot.entry, keys: .init(currentEpoch: 2, roots: [2: Self.key]))
      }
    }
  }

  @Test(arguments: [Activation.off, .legacyFormats, .free, .absentOwner])
  func offLegacyFreeAndAbsentOwnerActivationIsInert(_ activation: Activation) async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let context = try await Self.context(root: f.root, activation: activation)
    let before = f.control.read { ($0.keyReads, $0.rangeReads, $0.reservations) }
    if activation == .absentOwner {
      await #expect(throws: BackendArrivalCodeKeeper.Failure.unavailable) {
        _ = try await BackendArrivalCodeKeeper.attach(context, retained: nil, keeper: nil,
          unlock: TestUnlock(control: f.control), ports: f.ports) { _ in throw Failure.injected }
      }
    } else {
      let absent = try await BackendArrivalCodeKeeper.attach(context, retained: nil, keeper: nil,
        unlock: TestUnlock(control: f.control), ports: f.ports) { _ in throw Failure.injected }
      #expect(absent == nil)
    }
    let after = f.control.read { ($0.keyReads, $0.rangeReads, $0.reservations) }
    #expect(before.0 == after.0 && before.1 == after.1 && before.2 == after.2)
    await context.engine.stop()
  }

  @Test func unknownLoserProvenanceRefusesWithoutReadingAnArbitraryLivePath() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    try await f.admit(snapshot)
    let foreign = ArrivalGitRestoreWorkingVersion(modifiedNanoseconds: 9, originDeviceId: Self.other, versionId: UUID().uuidString.lowercased())
    let local = ArrivalGitRestoreWorkingVersion(modifiedNanoseconds: snapshot.file.modifiedNanoseconds,
      originDeviceId: snapshot.file.deviceId, versionId: snapshot.file.versionId)
    let conflict = ArrivalGitRestoreWorkingConflict(path: try #require(snapshot.file.path),
      existing: f.root.appendingPathComponent("never-read"), arriving: f.root.appendingPathComponent("never-read-either"),
      local: foreign, incoming: local)
    await #expect(throws: BackendArrivalCodeKeeper.Failure.missingOriginal) { try await f.owner.retainConflict(conflict) }
    #expect(!FileManager.default.fileExists(atPath: conflict.existing.path))
    #expect(!FileManager.default.fileExists(atPath: conflict.arriving.path))
  }

  @Test func causalDescendantWinsDespiteAnOlderClockAndKeepsItsParent() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let parent = try await f.snapshot(stamp: Self.now + 50_000)
    let child = try await f.snapshot(parents: [parent.entry.versionId], stamp: Self.now - 50_000)
    try await f.admit(parent)
    try await f.admit(child)
    let custody = try BackendArrivalCodeCustody(keeper: f.keeper, subject: Self.subject)
    let record = try #require(try custody.record(child.entry, keys: Self.keys()))
    #expect(record.head == child.entry)
    #expect(record.deadlines[parent.entry.versionId] != nil)
  }

  @Test func missingAncestryRefusesAdoptionInsteadOfInventingAClockWinner() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let current = try await f.snapshot()
    let unknown = try await f.snapshot(parents: [UUID().uuidString.lowercased()], stamp: Self.now + 999_999)
    try await f.admit(current)
    try await f.owner.retainOriginal(unknown.entry, material: unknown.original)
    await #expect(throws: CloudFailure.unavailable) {
      _ = try await f.owner.arrivalW8Perform(.catalog([unknown.entry]), lease: f.owner.lease)
    }
    let access = try await f.owner.manualAccess()
    #expect(try await access.open(BackendArrivalW8Delete.identity(current.entry), nil) == current.manifest)
  }

  @Test func stoppingAnOldAdapterDoesNotInvalidateItsAccountOrANewerAdapter() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let newer = try await f.reopened()
    await f.owner.stop()
    #expect(f.account.isActive)
    #expect(await newer.owner.canDeleteEverywhere())
    #expect(!(await f.owner.canDeleteEverywhere()))
    try await newer.owner.drain()
  }

  @Test func wrongRangeIdentityRefusesEvenWhenHashLengthAndEpochMatch() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    let forged = ArrivalPinnedRangeStage.Original(sourceId: "another-real-owner", originalId: snapshot.original.originalId,
      rawBytes: snapshot.original.rawBytes, rawSha256: snapshot.original.rawSha256, storageClass: .secrets, keyEpoch: 1)
    await #expect(throws: BackendArrivalCodeKeeper.Failure.invalidOriginal) {
      try await f.owner.retainOriginal(snapshot.entry, material: forged)
    }
    #expect(f.control.read { $0.reservations } == 0)
  }

  @Test func centralNoBinRoutesRefuseBeforeCallingTheRealCodeOwner() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let before = f.control.read { ($0.keyReads, $0.rangeReads, $0.historyReads) }
    let coordinator = BackendArrivalW8Delete(subject: Self.subject, deviceId: Self.device, lifetime: f.account,
      ports: .init(check: { try f.account.check() }, syncEnabled: { _ in true },
        mark: { try await f.owner.arrivalW8Mark($0, lease: $1) },
        target: { entry in
          guard let item = try await f.owner.arrivalW8Item(entry) else { return nil }
          return .init(item: item, route: "code")
        }, owners: { ["code": f.owner] }, manuals: {
          f.control.update { $0.historyReads += 1 }
          return [try await f.owner.manualAccess()]
        }, history: { _, _ in f.control.update { $0.historyReads += 1 }; throw Failure.injected },
        publish: { _, _ in throw Failure.injected }, sourceChanged: { _ in }, macName: { _ in "Scratch Mac" }))
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await coordinator.contents(allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) {
      _ = try await coordinator.open("unknown", version: nil, allowBin: false)
    }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) {
      _ = try await coordinator.putBack(UUID().uuidString.lowercased(), projectId: nil, allowBin: false)
    }
    let after = f.control.read { ($0.keyReads, $0.rangeReads, $0.historyReads) }
    #expect(before.0 == after.0 && before.1 == after.1 && before.2 == after.2)
    await coordinator.stop()
  }

  @Test func finishedReceiveStageAdmitsOriginalsAndReopensWithoutASecondContentStore() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    try await f.owner.receiveOriginal(snapshot.entry, original: snapshot.original) { offset, maximum in
      let start = Int(offset)
      return snapshot.manifest.subdata(in: start..<min(snapshot.manifest.count, start + maximum))
    }
    #expect(await f.ranges.stageIds().isEmpty)
    await f.owner.stop()
    let reopened = try await f.reopened()
    let custody = try BackendArrivalCodeCustody(keeper: reopened.keeper, subject: Self.subject)
    let material = try custody.material(snapshot.entry, keys: Self.keys())
    #expect(material.original == snapshot.original)
    #expect(material.members == snapshot.members)
  }

  @Test func retentionBorrowsTheAcquiredWriterReservationWithoutAcquiringItAgain() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    let reservation = try await f.ports.reserve([snapshot.entry], f.owner.lease)
    do {
      try await BackendArrivalCodeKeeper.withWriterReservation(reservation, account: f.account) {
        try await f.owner.retainOriginal(snapshot.entry, material: snapshot.original)
      }
      #expect(f.control.read { $0.reservations } == 1)
      #expect(throws: Failure.alreadyReserved) { try f.writer.install(snapshot.entry, bytes: snapshot.manifest) }
      await reservation.release()
    } catch { await reservation.release(); throw error }
  }

  @Test func aPresentTaskLocalLoanCannotSubstituteForAnAcquiredWriterToken() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    let released = try await f.ports.reserve([snapshot.entry], f.owner.lease)
    await released.release()
    await #expect(throws: Failure.alreadyReserved) {
      try await BackendArrivalCodeKeeper.withWriterReservation(released, account: f.account) {
        try await f.owner.retainOriginal(snapshot.entry, material: snapshot.original)
      }
    }
    let custody = try BackendArrivalCodeCustody(keeper: f.keeper, subject: Self.subject)
    #expect(try custody.record(snapshot.entry, keys: Self.keys()) == nil)
  }

  @Test func durablePendingReplayKeepsItsOriginalRpcAndRefusesAChangedGrant() async throws {
    let f = try await Fixture.make()
    defer { f.clean() }
    let snapshot = try await f.snapshot()
    try await f.admit(snapshot)
    let originalScope = f.control.scope()
    let pending = try await f.prepareDelete([snapshot])
    let signed = try await f.publishIndex(pending.entries, intent: pending.intent)
    await f.owner.stop()
    let reopened = try await f.reopened()
    f.control.update { $0.callerRevision = "a-new-grant" }
    await #expect(throws: NativeRPCError.self) { try await reopened.finalize(pending, signed: signed) }
    #expect(f.writer.copyExists(snapshot.entry))
    let custody = try BackendArrivalCodeCustody(keeper: reopened.keeper, subject: Self.subject)
    let actions = try custody.all(BackendArrivalCodeCustody.Action.self, category: "action", keys: Self.keys())
    let saved = try #require(actions.first)
    #expect(saved.caller.request == originalScope.rpc.requestID)
    #expect(saved.caller.revision == originalScope.revision)
    #expect(!saved.applied)
  }

  private enum Failure: Error, Equatable { case injected, absent, invalidRange, alreadyReserved }
  enum ReadFault: Sendable, Equatable { case short, oversize }
  enum Activation: Sendable, Equatable { case off, legacyFormats, free, absentOwner }
  private static func keys() -> BackendArrivalCodeCustody.Keys { .init(currentEpoch: 1, roots: [1: key]) }
  private static func actor(at: Int64 = now) -> CloudDeleteActor {
    .init(by: .ai, mac: device, macName: "Scratch Mac", session: "Scratch coding session",
      agent: "Scratch agent", at: at, group: UUID().uuidString.lowercased())
  }
  private static func pending(_ entries: [ArrivalEntry], actor: CloudDeleteActor = ArrivalG12Tests.actor(), scope: CloudDeleteScope = .everywhere)
    throws -> BackendArrivalW8Delete.PendingPublication {
    try BackendArrivalB9KeeperTransactions.pending(entries: entries, intent: actor.intent(place: "", scope: scope))
  }

  private struct Snapshot: Codable, Sendable {
    let entry: ArrivalEntry
    let original: ArrivalPinnedRangeStage.Original
    let members: [BackendArrivalCodeKeeper.MemberOriginal]
    let manifest: Data
    var file: BackendArrivalCodeKeeper.MemberOriginal { members[1] }
  }

  /// Only this locked synthetic service/writer control is shared across fixture actors.
  private final class Control: @unchecked Sendable {
    struct Values {
      var now = ArrivalG12Tests.now
      var current = true
      var choice = true
      var failFresh = false
      var failAcknowledgement = false
      var failApplyReadback = false
      var beforeCommit: (@Sendable () -> Void)?
      var keyReads = 0, rangeReads = 0, reservations = 0, removals = 0, applies = 0
      var registrations = 0, historyReads = 0, abandons = 0, restages = 0, acknowledgements = 0
      var networkOrGitCalls = 0
      var generation: Int64 = 0
      var callerRevision = "scratch-original-grant"
      let callerRequest = UUID()
      var latest: ArrivalVerifiedIndex?
      var receipts: [String: ArrivalIndexPublished] = [:]
      var verified: [String: ArrivalVerifiedIndex] = [:]
      var authored: [String: [BackendArrivalCodeKeeper.Authored]] = [:]
    }
    private let lock = NSLock()
    private var values = Values()
    func read<T>(_ operation: (Values) throws -> T) rethrows -> T { try lock.withLock { try operation(values) } }
    func scope() -> BackendArrivalB10Scope {
      read { values in
        .init(subject: ArrivalG12Tests.subject, revision: values.callerRevision,
          rpc: .init(caller: .pairedDevice, ownerID: "scratch-code-caller", requestID: values.callerRequest,
            capabilities: ["cloud.delete"]), projects: ["g12-project"], folders: nil, providers: nil)
      }
    }
    @discardableResult func update<T>(_ operation: (inout Values) throws -> T) rethrows -> T {
      try lock.withLock { try operation(&values) }
    }
  }

  private final class Permission: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    func revoke() { lock.withLock { active = false } }
    func allowed() -> Bool { lock.withLock { active } }
  }

  private struct TestUnlock: ArrivalUnlockPort {
    let control: Control
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
      control.update { $0.keyReads += 1 }
      guard keyEpoch == 1 else { throw ArrivalUnlockFailure.missingRoot }
      return ArrivalG12Tests.key
    }
  }

  private actor Gate {
    private var entered = false, released = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var blocked: CheckedContinuation<Void, Never>?
    func enter() async {
      entered = true
      enteredWaiter?.resume()
      enteredWaiter = nil
      if !released { await withCheckedContinuation { blocked = $0 } }
    }
    func waitUntilEntered() async {
      if !entered { await withCheckedContinuation { enteredWaiter = $0 } }
    }
    func release() {
      released = true
      blocked?.resume()
      blocked = nil
    }
  }

  /// Synthetic G05/G06 ports retain actual encrypted scratch files and reopen their metadata.
  /// They validate the adapter; production always uses Engine.arrivalContent/arrivalReceiveStage.
  private actor Ranges {
    let directory: URL
    let control: Control
    private var snapshots: [String: Snapshot]
    private var stages: [String: (ArrivalPinnedRangeStage.Original, Data)] = [:]
    private var readFault: ReadFault?
    private var bundles: [String: (ArrivalSealedBundle, CloudPublicJWK)] = [:]
    init(directory: URL, control: Control) throws {
      self.directory = directory
      self.control = control
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let metadata = directory.appendingPathComponent("snapshots.sealed")
      if FileManager.default.fileExists(atPath: metadata.path) {
        snapshots = try JSONDecoder().decode([String: Snapshot].self, from: Self.open(Data(contentsOf: metadata), aad: "metadata"))
      } else { snapshots = [:] }
    }
    private static func seal(_ bytes: Data, aad: String) throws -> Data {
      let box = try AES.GCM.seal(bytes, using: SymmetricKey(data: ArrivalG12Tests.key), authenticating: Data(aad.utf8))
      guard let combined = box.combined else { throw Failure.absent }
      return combined
    }
    private static func open(_ bytes: Data, aad: String) throws -> Data {
      try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: SymmetricKey(data: ArrivalG12Tests.key), authenticating: Data(aad.utf8))
    }
    private func save() throws {
      let bytes = try Self.seal(JSONEncoder().encode(snapshots), aad: "metadata")
      try bytes.write(to: directory.appendingPathComponent("snapshots.sealed"), options: .atomic)
    }
    func put(_ bytes: Data) throws -> ArrivalPinnedRangeStage.Original {
      let id = UUID().uuidString.lowercased()
      let original = ArrivalPinnedRangeStage.Original(sourceId: "scratch-code-source", originalId: id,
        rawBytes: Int64(bytes.count), rawSha256: CloudSyncBytes.hash(bytes), storageClass: .secrets, keyEpoch: 1)
      try Self.seal(bytes, aad: original.sourceId + original.originalId).write(to: directory.appendingPathComponent(id), options: .atomic)
      return original
    }
    func bundleSlices(_ bytes: Data, id: String, version: String) async throws -> [ArrivalSlice] {
      guard !bytes.isEmpty else { return [] }
      let signing = P256.Signing.PrivateKey()
      let slice = ArrivalManifestSlice(entryId: id, versionId: version, fileOffset: .zero,
        partOffset: .zero, length: try .init(Int64(bytes.count)), sha256: CloudSyncBytes.hash(bytes))
      let bundle = try await CloudArrivalBundle(context: .init(subject: ArrivalG12Tests.subject,
        projectId: "g12-project", kind: "code", storageClass: .secrets, keyEpoch: 1,
        createdBy: ArrivalG12Tests.device, createdAt: ArrivalG12Tests.now))
        .seal(manifest: [slice], rootKey: ArrivalG12Tests.key,
          signer: { CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation) },
          read: { offset, maximum in bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + maximum)) })
      bundles[bundle.descriptor.bundleId] = (bundle, try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
      return [.init(bundleId: bundle.descriptor.bundleId, partNumber: 1, offset: .zero,
        length: slice.length, sha256: slice.sha256)]
    }
    func indexMembers(_ entries: [ArrivalEntry]) throws -> [ArrivalIndexMember] {
      var ids = Set<String>()
      for entry in entries where entry.removed == nil {
        ids.formUnion(entry.slices.map(\.bundleId))
        let capture = try JSONDecoder().decode(ArrivalGitCaptureResult.self, from: snapshot(entry).manifest)
        ids.formUnion(capture.files.flatMap(\.slices).map(\.bundleId))
      }
      return try ids.sorted().map { id in
        guard let value = bundles[id] else { throw Failure.absent }
        return .init(bundleId: id, descriptorHash: try CloudArrivalWire.descriptorHash(value.0.descriptor))
      }
    }
    func descriptor(_ id: String) throws -> ArrivalDescriptorAnswer {
      guard let value = bundles[id] else { throw Failure.absent }
      return try .init(requestId: UUID().uuidString.lowercased(), descriptorHash: CloudArrivalWire.descriptorHash(value.0.descriptor),
        descriptor: value.0.descriptor, authorSignPublicJwk: value.1)
    }
    func download(_ descriptor: ArrivalDescriptor) throws -> Data {
      guard let value = bundles[descriptor.bundleId], value.0.descriptor == descriptor else { throw Failure.absent }
      return value.0.ciphertext
    }
    func add(_ snapshot: Snapshot) throws { snapshots[snapshot.entry.versionId] = snapshot; try save() }
    func snapshot(_ entry: ArrivalEntry) throws -> Snapshot {
      guard let value = snapshots[entry.versionId], value.entry == entry else { throw Failure.absent }
      return value
    }
    func bind(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) throws {
      guard try snapshot(entry).original == original else { throw BackendArrivalCodeKeeper.Failure.invalidOriginal }
    }
    func members(_ entry: ArrivalEntry) throws -> [BackendArrivalCodeKeeper.MemberOriginal] { try snapshot(entry).members }
    func omitMember(_ version: String) throws {
      guard let old = snapshots[version] else { throw Failure.absent }
      snapshots[version] = .init(entry: old.entry, original: old.original, members: [old.members[0]], manifest: old.manifest)
      try save()
    }
    func setReadFault(_ fault: ReadFault) { readFault = fault }
    func read(_ original: ArrivalPinnedRangeStage.Original, _ offset: Int64, _ maximum: Int) throws -> Data {
      control.update { $0.rangeReads += 1 }
      guard offset >= 0, maximum > 0 else { throw Failure.invalidRange }
      let sealed = try Data(contentsOf: directory.appendingPathComponent(original.originalId))
      let bytes = try Self.open(sealed, aad: original.sourceId + original.originalId)
      guard Int64(bytes.count) == original.rawBytes, offset <= original.rawBytes else { throw Failure.invalidRange }
      if let readFault, offset < original.rawBytes {
        switch readFault {
        case .short: return Data()
        case .oversize: return Data(repeating: 1, count: maximum + 1)
        }
      }
      return bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + maximum))
    }
    func corrupt(_ original: ArrivalPinnedRangeStage.Original) throws {
      try Data("corrupted encrypted bytes".utf8).write(to: directory.appendingPathComponent(original.originalId), options: .atomic)
    }
    func register(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) throws {
      try bind(entry, original: original)
      control.update { $0.registrations += 1 }
    }
    func begin(_ original: ArrivalPinnedRangeStage.Original) -> String {
      let id = UUID().uuidString.lowercased()
      stages[id] = (original, Data())
      return id
    }
    func accept(_ id: String, _ offset: Int64, _ bytes: Data) throws {
      guard var value = stages[id], offset == Int64(value.1.count), offset + Int64(bytes.count) <= value.0.rawBytes else { throw Failure.invalidRange }
      value.1.append(bytes)
      stages[id] = value
    }
    func finish(_ id: String) throws -> ArrivalPinnedRangeStage.Original {
      guard let value = stages[id], value.0.rawBytes == Int64(value.1.count), value.0.rawSha256 == CloudSyncBytes.hash(value.1) else { throw Failure.invalidRange }
      return value.0
    }
    func readStage(_ id: String, _ offset: Int64, _ maximum: Int) throws -> Data {
      guard let value = stages[id], offset >= 0, offset <= Int64(value.1.count), maximum > 0 else { throw Failure.invalidRange }
      return value.1.subdata(in: Int(offset)..<min(value.1.count, Int(offset) + maximum))
    }
    func retainStage(_ entry: ArrivalEntry, _ original: ArrivalPinnedRangeStage.Original, _ id: String) throws {
      guard try finish(id) == original else { throw Failure.invalidRange }
      try bind(entry, original: original)
    }
    func abandon(_ id: String) { stages[id] = nil; control.update { $0.abandons += 1 } }
    func stageIds() -> Set<String> { Set(stages.keys) }
    func content() -> BackendArrivalCodeKeeper.Content {
      .init(bind: { try await self.bind($0, original: $1) }, read: { try await self.read($0, $1, $2) },
        members: { try await self.members($0) }, register: { try await self.register($0, original: $1) },
        begin: { await self.begin($0) }, accept: { try await self.accept($0, $1, $2) },
        finish: { try await self.finish($0) }, readStage: { try await self.readStage($0, $1, $2) },
        retainStage: { try await self.retainStage($0, $1, $2) }, abandon: { await self.abandon($0) })
    }
  }

  /// The scratch writer's own reservation excludes every scratch ordinary/remove/apply write.
  /// Its lock covers synchronous commits only; durable operation receipts settle replay.
  private final class Writer: @unchecked Sendable {
    let root: URL
    let control: Control
    private let lock = NSRecursiveLock()
    private var reserved: UUID?
    init(root: URL, control: Control) throws {
      self.root = root
      self.control = control
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    private func file(_ entry: ArrivalEntry) -> URL { root.appendingPathComponent(CloudSyncBytes.hash(Data(entry.recordId.utf8)) + ".copy") }
    func install(_ entry: ArrivalEntry, bytes: Data) throws {
      try lock.withLock {
        guard reserved == nil else { throw Failure.alreadyReserved }
        try bytes.write(to: file(entry), options: .atomic)
      }
    }
    func copyExists(_ entry: ArrivalEntry) -> Bool { lock.withLock { FileManager.default.fileExists(atPath: file(entry).path) } }
    func open(_ entry: ArrivalEntry) throws -> Data { try lock.withLock { try Data(contentsOf: file(entry)) } }
    func acquire() throws -> UUID {
      try lock.withLock {
        guard reserved == nil else { throw Failure.alreadyReserved }
        let id = UUID()
        reserved = id
        control.update { $0.reservations += 1 }
        return id
      }
    }
    func release(_ id: UUID) { lock.withLock { if reserved == id { reserved = nil } } }
    func commit(_ id: UUID, _ work: () throws -> Void) throws {
      try lock.withLock {
        guard reserved == id else { throw Failure.alreadyReserved }
        let callback = control.update { values in let value = values.beforeCommit; values.beforeCommit = nil; return value }
        callback?()
        try work()
      }
    }
    func check(_ id: UUID, entries: [ArrivalEntry]) throws {
      guard lock.withLock({ reserved == id }), entries.allSatisfy({ $0.projectId == "g12-project" && $0.rootId == "g12-root" }) else {
        throw BackendArrivalCodeKeeper.Failure.changed
      }
    }
    func remove(_ original: ArrivalEntry, removed: ArrivalEntry) throws {
      let receipt = root.appendingPathComponent("removed-" + removed.versionId)
      if FileManager.default.fileExists(atPath: receipt.path) {
        guard try Data(contentsOf: receipt) == JSONEncoder().encode(original) else { throw Failure.injected }
        return
      }
      // Retain an exact operation receipt before the app-owned copy disappears.
      try JSONEncoder().encode(original).write(to: receipt, options: .atomic)
      if FileManager.default.fileExists(atPath: file(original).path) { try FileManager.default.removeItem(at: file(original)) }
      control.update { $0.removals += 1 }
    }
    func verifyRemoved(_ original: ArrivalEntry, removed: ArrivalEntry) throws {
      guard !copyExists(original), try Data(contentsOf: root.appendingPathComponent("removed-" + removed.versionId)) == JSONEncoder().encode(original) else {
        throw Failure.injected
      }
    }
    func apply(_ entries: [ArrivalEntry], snapshots: [Snapshot]) throws {
      for entry in entries {
        guard let snapshot = snapshots.first(where: { $0.entry == entry }) else { throw Failure.absent }
        // The test writer's copy holds the selected ORIGINAL reconstruction manifest. The
        // newly authored source manifest is separate and must have a new snapshot identity.
        let source = try Data(contentsOf: root.deletingLastPathComponent().appendingPathComponent("prepared-source-" + entry.versionId))
        let originalData = try JSONDecoder().decode(ArrivalGitCaptureResult.self, from: source)
        let authoredData = try JSONDecoder().decode(ArrivalGitCaptureResult.self, from: snapshot.manifest)
        guard originalData.facts.worktrees.flatMap(\.files).map(\.sha256) == authoredData.facts.worktrees.flatMap(\.files).map(\.sha256) else { throw Failure.injected }
        let marker = root.appendingPathComponent("applied-" + entry.versionId)
        try source.write(to: file(entry), options: .atomic)
        try JSONEncoder().encode(originalData.facts.parents).write(to: marker, options: .atomic)
      }
      control.update { $0.applies += 1 }
    }
  }

  // The real non-Sendable keeper is observed only after each awaited owner operation finishes.
  // Concurrent tests touch it exclusively through the actor and the scratch writer reservation.
  private struct Fixture: @unchecked Sendable {
    let root: URL
    let keeper: BackendCloudVersionKeeper
    let actions: BackendCodeBackupActions
    let retained: BackendArrivalB2CodeOwners.Retained
    let owner: BackendArrivalCodeKeeper
    let ranges: Ranges
    let writer: Writer
    let control: Control
    let account: CloudArrivalWriteLifetime
    let ports: BackendArrivalCodeKeeper.Ports

    static func make(root existing: URL? = nil, control existingControl: Control? = nil,
      account existingAccount: CloudArrivalWriteLifetime? = nil) async throws -> Fixture {
      let root = existing ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-g12-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let control = existingControl ?? Control(), account = existingAccount ?? CloudArrivalWriteLifetime()
      let ranges = try Ranges(directory: root.appendingPathComponent("ranges"), control: control)
      let writer = try Writer(root: root.appendingPathComponent("writer"), control: control)
      let ledger = BackendCodeBackupLedger(file: root.appendingPathComponent("ledger.json"))
      let git = NoGit(control: control)
      let projects = BackendCodeBackupProjects(projects: { [] }, reader: .init(runner: BackendGitRunner(inheritedEnvironment: [:], loginPath: { "/usr/bin" }),
        context: .init(caller: .nativeApp, ownerID: "arrival-g12-scratch")), github: NoGitHub())
      let actions = BackendCodeBackupActions(projects: projects, ledger: ledger, account: NoAccount(), git: git, mac: "scratch", macTitle: "Scratch Mac")
      let retained = await actions.arrivalB2RetainedOwners()
      nonisolated(unsafe) let keeper = BackendCloudVersionKeeper(root: root.appendingPathComponent("versions"))
      let ports = BackendArrivalCodeKeeper.Ports(current: { control.read { $0.current } },
        checkCommit: { guard control.read({ $0.current }) else { throw CancellationError() } },
        caller: { control.scope() }, checkCaller: { try $0.requireSame(control.scope()) },
        choice: { _ in control.read { $0.choice } }, reserve: { _, _ in
          let token = try writer.acquire()
          return .init(withCommit: { try writer.commit(token, $0) }, check: { try writer.check(token, entries: $0) },
            remove: { try writer.remove($0, removed: $1) }, verifyRemoved: { try writer.verifyRemoved($0, removed: $1) },
            prepare: { selected, fresh, id in
              if let old = control.read({ $0.authored[id] }) { return old }
              var authored: [BackendArrivalCodeKeeper.Authored] = []
              var prepared: [Snapshot] = []
              for entry in selected {
                let old = try await ranges.snapshot(entry)
                let parents = Array(Set([entry.versionId] + fresh.filter { $0.recordId == entry.recordId }.map(\.versionId))).sorted()
                let snapshot = try await ArrivalG12Tests.reauthor(old, ranges: ranges, parents: parents, stamp: control.read { $0.now })
                try old.manifest.write(to: root.appendingPathComponent("prepared-source-" + snapshot.entry.versionId), options: .atomic)
                authored.append(.init(entry: snapshot.entry, material: snapshot.original, members: snapshot.members))
                prepared.append(snapshot)
              }
              try JSONEncoder().encode(prepared).write(to: root.appendingPathComponent("prepared-operation-" + id), options: .atomic)
              control.update { $0.authored[id] = authored }
              return authored
            }, restage: { authored, id in
              let bytes = try Data(contentsOf: root.appendingPathComponent("prepared-operation-" + id))
              let prepared = try JSONDecoder().decode([Snapshot].self, from: bytes)
              guard prepared.map(\.entry) == authored.map(\.entry) else { throw Failure.injected }
              control.update { $0.restages += 1; $0.authored[id] = authored }
            }, apply: { entries in
              // The asynchronous preparation has already made the immutable snapshots available.
              // The sync writer reads their small fixture manifests from its prepared side files.
              let snapshots = try entries.map { entry in
                let bytes = try Data(contentsOf: root.appendingPathComponent("prepared-" + entry.versionId))
                return try JSONDecoder().decode(Snapshot.self, from: bytes)
              }
              try writer.apply(entries, snapshots: snapshots)
            }, verifyApplied: { entries in
              if control.read({ $0.failApplyReadback }) { throw Failure.injected }
              for entry in entries {
                let expected = try Data(contentsOf: root.appendingPathComponent("prepared-source-" + entry.versionId))
                guard try writer.open(entry) == expected else { throw Failure.injected }
              }
            }, release: { writer.release(token) })
        }, fresh: {
          try control.update { values in
            values.historyReads += 1
            guard !values.failFresh, let index = values.latest else { throw Failure.injected }
            return index
          }
        }, publish: { entries in
          let previous = control.read { $0.latest?.entries ?? [] }
          let ids = Set(entries.map(BackendArrivalW8Delete.identity))
          let merged = previous.filter { !ids.contains(BackendArrivalW8Delete.identity($0)) } + entries
          let generation = control.update { $0.generation += 1; return $0.generation }
          let signed = try await ArrivalG12Tests.signed(merged, generation: generation, committedAt: control.read { $0.now }, ranges: ranges)
          control.update { $0.latest = signed.index; $0.receipts[signed.receipt.requestId] = signed.receipt; $0.verified[signed.receipt.requestId] = signed.index }
          return signed.receipt
        }, accepted: { id in control.read { $0.receipts[id] } },
        verifiedPublication: { id in try control.read { values in guard let index = values.verified[id.requestId] else { throw Failure.absent }; return index } },
        acknowledge: { id, owner in
          try control.update { values in
            guard !values.failAcknowledgement else { throw Failure.injected }
            guard values.receipts[id] != nil, owner == "code:" + ArrivalG12Tests.subject else { throw Failure.injected }
            values.acknowledgements += 1
          }
        }, name: { _ in "Scratch Mac" }, now: { control.read { $0.now } })
      let owner = try BackendArrivalCodeKeeper(subject: ArrivalG12Tests.subject, deviceId: ArrivalG12Tests.device,
        epoch: 1, account: account, retained: retained, keeper: keeper, unlock: TestUnlock(control: control), content: await ranges.content(), ports: ports)
      return .init(root: root, keeper: keeper, actions: actions, retained: retained, owner: owner, ranges: ranges,
        writer: writer, control: control, account: account, ports: ports)
    }
    func snapshot(repo: String = "repository", parents: [String] = [], bytes: Data = Data("unfinished work".utf8), stamp: Int64 = ArrivalG12Tests.now) async throws -> Snapshot {
      try await ArrivalG12Tests.snapshot(ranges: ranges, repo: repo, parents: parents, bytes: bytes, stamp: stamp)
    }
    func admit(_ snapshot: Snapshot) async throws {
      try writer.install(snapshot.entry, bytes: snapshot.manifest)
      try await owner.retainOriginal(snapshot.entry, material: snapshot.original)
      _ = try await owner.arrivalW8Perform(.catalog([snapshot.entry]), lease: owner.lease)
      let signed = try await publishIndex([snapshot.entry])
      try await owner.acceptCatalog(signed.index)
    }
    func prepareDelete(_ snapshots: [Snapshot], scope: CloudDeleteScope = .everywhere, actor: CloudDeleteActor = ArrivalG12Tests.actor()) async throws -> BackendArrivalW8Delete.PendingPublication {
      var items: [CloudDeleteItem] = []
      for snapshot in snapshots { items.append(try #require(try await owner.arrivalW8Item(snapshot.entry))) }
      _ = try await owner.arrivalW8Perform(.delete(items, snapshots.map(\.entry), scope, actor), lease: owner.lease)
      return try ArrivalG12Tests.pending(snapshots.map(\.entry), actor: actor, scope: scope)
    }
    func publishIndex(_ entries: [ArrivalEntry], intent: ArrivalDeleteIntent? = nil, committedAt: Int64 = ArrivalG12Tests.now) async throws -> Signed {
      let generation = control.update { $0.generation += 1; return $0.generation }
      let signed = try await ArrivalG12Tests.signed(entries, intent: intent, generation: generation, committedAt: committedAt, ranges: ranges)
      control.update { $0.latest = signed.index; $0.receipts[signed.receipt.requestId] = signed.receipt; $0.verified[signed.receipt.requestId] = signed.index }
      return signed
    }
    func finalize(_ pending: BackendArrivalW8Delete.PendingPublication, signed: Signed) async throws {
      _ = try await owner.arrivalW8Perform(.recordPublication(pending, signed.receipt), lease: owner.lease)
      _ = try await BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(signed.index) {
        try await owner.arrivalW8Perform(.published(pending, signed.receipt), lease: owner.lease)
      }
    }
    struct Deletion: Sendable { let pending: BackendArrivalW8Delete.PendingPublication; let receipt: ArrivalIndexPublished }
    func delete(_ snapshots: [Snapshot], scope: CloudDeleteScope = .everywhere, actor: CloudDeleteActor = ArrivalG12Tests.actor(), acceptedAt: Int64 = ArrivalG12Tests.now) async throws -> Deletion {
      let pending = try await prepareDelete(snapshots, scope: scope, actor: actor)
      let signed = try await publishIndex(pending.entries, intent: pending.intent, committedAt: acceptedAt)
      try await finalize(pending, signed: signed)
      return .init(pending: pending, receipt: signed.receipt)
    }
    func reopened() async throws -> Fixture {
      control.update { $0.authored.removeAll() }
      return try await Self.make(root: root, control: control, account: account)
    }
    func clean() { try? FileManager.default.removeItem(at: root) }
  }

  private static func snapshot(ranges: Ranges, repo: String, parents: [String], bytes: Data, stamp: Int64) async throws -> Snapshot {
    let path = try PortablePath(anchor: .project, projectId: "g12-project", rootId: "g12-root", segments: [repo])
    let filePath = try PortablePath(anchor: .project, projectId: "g12-project", rootId: "g12-root", segments: [repo, "main.swift"])
    let version = UUID().uuidString.lowercased()
    let history = try await ranges.put(Data("synthetic full pack".utf8)), file = try await ranges.put(bytes)
    let head = CloudArrivalRepositoryFacts.Head(ref: "refs/heads/main", oid: String(repeating: "a", count: 40))
    let fileVersion = UUID().uuidString.lowercased(), historyVersion = UUID().uuidString.lowercased()
    let working = CloudArrivalRepositoryFacts.WorkingFile(recordId: "working-member-" + repo, path: filePath,
      sha256: file.rawSha256, bytes: file.rawBytes, mode: 0o100644, modifiedNanoseconds: stamp * 1_000_000,
      symlinkTarget: nil, tracked: true, staged: false, unstaged: true)
    let historySlices = try await ranges.bundleSlices(Data("synthetic full pack".utf8), id: "history-" + repo, version: historyVersion)
    let fileSlices = try await ranges.bundleSlices(bytes, id: working.recordId, version: fileVersion)
    let facts = CloudArrivalRepositoryFacts(repoId: repo, projectId: "g12-project", rootId: "g12-root", path: path,
      objectFormat: "sha1", remotes: [], refs: [], head: head, stashes: [],
      worktrees: [.init(worktreeId: "tree-" + repo, path: path, head: head, branch: "refs/heads/main", localRefs: [], indexEntries: [],
        workingFiles: [working.recordId], deletedPaths: [], files: [working], indexSha256: nil)], submodules: [], lfs: [],
      historyObjects: historySlices.map { .init(bundleId: $0.bundleId, prerequisites: [],
        sha256: history.rawSha256, full: true) }, requiredObjectIds: [], snapshotId: version, parents: parents, sourceStable: true)
    let capture = ArrivalGitCaptureResult(facts: facts, files: [
      .init(entryId: "history-" + repo, versionId: historyVersion, role: .history, bytes: try .init(history.rawBytes),
        sha256: history.rawSha256, prerequisites: [], full: true, storageClass: .secrets, slices: historySlices),
      .init(entryId: working.recordId, versionId: fileVersion, role: .workingFile, bytes: try .init(file.rawBytes),
        sha256: file.rawSha256, prerequisites: [], full: true, storageClass: .secrets, slices: fileSlices)])
    let manifest = try BackendArrivalW2Code.manifest(capture), original = try await ranges.put(manifest)
    let entry = ArrivalEntry(kind: "code", recordId: BackendArrivalW2Code.recordId(repoId: repo), projectId: "g12-project", rootId: "g12-root",
      versionId: version, parents: parents, originDeviceId: device, modifiedAt: stamp, storageClass: .secrets, keyEpoch: 1,
      platforms: [.macos], path: path, payloadType: BackendArrivalW2Code.payloadType,
      payload: CloudValue(.object([.init("repoId", .string(repo))])), rawBytes: try .init(Int64(manifest.count)),
      rawSha256: CloudSyncBytes.hash(manifest),
      slices: try await ranges.bundleSlices(manifest, id: BackendArrivalW2Code.recordId(repoId: repo), version: version))
    let snapshot = Snapshot(entry: entry, original: original, members: [
      .init(entryId: "history-" + repo, versionId: historyVersion, original: history, path: nil, parents: [], deviceId: device, modifiedNanoseconds: stamp * 1_000_000),
      .init(entryId: working.recordId, versionId: fileVersion, original: file, path: filePath, parents: [], deviceId: device, modifiedNanoseconds: stamp * 1_000_000)], manifest: manifest)
    try await ranges.add(snapshot)
    let directory = await ranges.directory.deletingLastPathComponent()
    try JSONEncoder().encode(snapshot).write(to: directory.appendingPathComponent("prepared-" + entry.versionId), options: .atomic)
    return snapshot
  }

  private static func reauthor(_ selected: Snapshot, ranges: Ranges, parents: [String], stamp: Int64) async throws -> Snapshot {
    let capture = try JSONDecoder().decode(ArrivalGitCaptureResult.self, from: selected.manifest)
    let old = capture.facts, version = UUID().uuidString.lowercased()
    let facts = CloudArrivalRepositoryFacts(repoId: old.repoId, projectId: old.projectId, rootId: old.rootId,
      path: old.path, objectFormat: old.objectFormat, remotes: old.remotes, refs: old.refs, head: old.head,
      stashes: old.stashes, worktrees: old.worktrees, submodules: old.submodules, lfs: old.lfs,
      historyObjects: old.historyObjects, requiredObjectIds: old.requiredObjectIds, snapshotId: version, parents: parents, sourceStable: true)
    let manifest = try BackendArrivalW2Code.manifest(.init(facts: facts, files: capture.files))
    let original = try await ranges.put(manifest)
    let entry = ArrivalEntry(kind: "code", recordId: selected.entry.recordId, projectId: selected.entry.projectId, rootId: selected.entry.rootId,
      versionId: version, parents: parents, originDeviceId: device, modifiedAt: stamp, storageClass: .secrets, keyEpoch: 1,
      platforms: selected.entry.platforms, path: selected.entry.path, payloadType: selected.entry.payloadType, payload: selected.entry.payload,
      rawBytes: try .init(Int64(manifest.count)), rawSha256: CloudSyncBytes.hash(manifest), slices: [.init(bundleId: UUID().uuidString.lowercased(),
        partNumber: 1, offset: .zero, length: try .init(Int64(manifest.count)), sha256: CloudSyncBytes.hash(manifest))])
    let snapshot = Snapshot(entry: entry, original: original, members: selected.members, manifest: manifest)
    try await ranges.add(snapshot)
    let root = await ranges.directory.deletingLastPathComponent()
    try JSONEncoder().encode(snapshot).write(to: root.appendingPathComponent("prepared-" + version), options: .atomic)
    return snapshot
  }

  private struct Signed: Sendable { let index: ArrivalVerifiedIndex; let receipt: ArrivalIndexPublished }
  private static func signed(_ entries: [ArrivalEntry], intent: ArrivalDeleteIntent? = nil,
    generation: Int64, committedAt: Int64 = now, complete: Bool = true, ranges: Ranges? = nil) async throws -> Signed {
    let live = entries.filter { $0.removed == nil }
    var kinds: [ArrivalInventoryKind] = [], leaves: [ArrivalInventoryLeaf] = []
    for kind in Set(entries.map(\.kind)).sorted() {
      let summary = try ArrivalWholeSetProof.records(live.filter { $0.kind == kind })
      kinds.append(.init(kind: kind, items: try .init(summary.count), bytes: try .init(summary.bytes), root: summary.root))
      leaves.append(.init(id: kind, summary: summary))
    }
    let whole = try ArrivalWholeSetProof.records(live)
    let inventory = ArrivalInventory(complete: complete, items: try .init(whole.count), bytes: try .init(whole.bytes),
      root: try ArrivalWholeSetProof.branches(leaves).root, kinds: kinds)
    let signingKey = P256.Signing.PrivateKey()
    let jwk = try CloudSecretsCrypto.publicJWK(signingKey.publicKey.x963Representation)
    let signer: CloudSyncSigner = { CloudSecretsCrypto.encode(try signingKey.signature(for: $0).rawRepresentation) }
    let parts = IndexParts(jwk: jwk, ranges: ranges)
    let members = try await ranges?.indexMembers(entries)
    let header = ArrivalIndexHeader(projectId: nil, generation: try .init(generation), parentGenerations: [try .init(generation - 1)],
      scanComplete: complete, kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: inventory.bytes)
    let rows = entries.sorted { [$0.kind, $0.projectId ?? "", $0.recordId, $0.versionId].lexicographicallyPrecedes([$1.kind, $1.projectId ?? "", $1.recordId, $1.versionId]) }
    var data = try CloudArrivalWire.encode(header) + Data([10])
    for row in rows { data.append(try CloudArrivalWire.encode(row)); data.append(10) }
    let immutable = data
    let codec = CloudArrivalBundle(context: .init(subject: subject, projectId: nil, kind: "account", storageClass: .secrets,
      keyEpoch: 1, createdBy: device, createdAt: now, format: CloudArrivalWire.indexFormat))
    let descriptor = try await codec.sealIndex(rootKey: key, signer: signer, read: { offset, maximum in
      guard offset <= Int64(immutable.count) else { throw Failure.invalidRange }
      return immutable.subdata(in: Int(offset)..<min(immutable.count, Int(offset) + maximum))
    }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine, emit: { part, bytes in await parts.accept(part.n, bytes) })
    await parts.install(descriptor)
    let request = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
      parentGeneration: try .init(generation - 1), descriptorHash: try CloudArrivalWire.descriptorHash(descriptor),
      indexBundleIds: [descriptor.bundleId], inventory: inventory, signature: "", members: members, deleteIntent: intent)
    let signature = try await signer(CloudArrivalWire.indexSignatureMessage(subject: subject, request: request))
    let answer = ArrivalIndexAnswer(requestId: request.requestId, generation: try .init(generation), descriptorHash: request.descriptorHash,
      indexBundleIds: request.indexBundleIds, inventory: inventory, createdBy: device, signature: signature,
      members: members, deleteIntent: intent, publisherSignPublicJwk: jwk, committedAt: committedAt)
    let receiver = CloudArrivalReceiver(subject: subject, parts: parts, trust: IndexTrust(jwk: jwk),
      unlock: TestUnlock(control: Control()), placement: NoPlacement())
    let verified = try await receiver.readIndex(answer, projectId: nil)
    return .init(index: verified, receipt: .init(requestId: request.requestId, generation: try .init(generation),
      parentGeneration: try .init(generation - 1), descriptorHash: request.descriptorHash, inventory: inventory,
      sequence: try .init(generation), committedAt: committedAt))
  }

  private actor IndexParts: ArrivalReceivePartPort {
    let jwk: CloudPublicJWK
    private var manifest: ArrivalDescriptor?
    private var payloads: [Int: Data] = [:]
    let ranges: Ranges?
    init(jwk: CloudPublicJWK, ranges: Ranges?) { self.jwk = jwk; self.ranges = ranges }
    func accept(_ number: Int, _ bytes: Data) { payloads[number] = bytes }
    func install(_ descriptor: ArrivalDescriptor) { manifest = descriptor }
    func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
      if let manifest, manifest.bundleId == bundleId {
        return try .init(requestId: UUID().uuidString.lowercased(), descriptorHash: CloudArrivalWire.descriptorHash(manifest), descriptor: manifest, authorSignPublicJwk: jwk)
      }
      guard let ranges else { throw Failure.absent }
      return try await ranges.descriptor(bundleId)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data {
      if descriptor == manifest, let bytes = payloads[partNumber] { return bytes }
      guard partNumber == 1, let ranges else { throw Failure.absent }
      return try await ranges.download(descriptor)
    }
  }
  private struct IndexTrust: ArrivalReceiveTrustPort {
    let jwk: CloudPublicJWK
    func authorKey(deviceId: String) -> CloudPublicJWK { jwk }
  }
  private struct NoPlacement: ArrivalPlacementPort {
    func stage(entry: ArrivalEntry) throws { throw Failure.injected }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) throws { throw Failure.injected }
    func verifyAndCommit(entry: ArrivalEntry) throws -> ArrivalPlacementReceipt { throw Failure.injected }
    func abandon(entry: ArrivalEntry) {}
  }
  private struct NoAccount: BackendCodeBackupAccount {
    func login() -> String? { nil }
    func repositories() -> [BackendCodeBackupRepo] { [] }
    func repository(_ home: String) -> BackendCodeBackupRepo? { nil }
    func create(name: String, description: String) -> BackendCodeBackupCreated { .refused("scratch") }
    func transport(_ home: String) -> BackendCodeBackupTransport? { nil }
    func quiet(_ home: String) -> Bool { false }
  }
  private struct NoGitHub: BackendCodeBackupGitHubReading {
    func visibility(of homes: Set<String>) -> BackendCodeBackupGitHubAnswer { .signedOut }
  }
  private struct NoGit: BackendCodeBackupGitRunning {
    let control: Control
    func run(cwd: String, arguments: [String], environment: [String: String], timeoutMilliseconds: Int, maximumBytes: Int) throws -> BackendGitOutcome {
      control.update { $0.networkOrGitCalls += 1 }
      throw Failure.injected
    }
  }

  private struct NoHTTP: BackendCloudAccountHTTP, ArrivalHTTPPort {
    func send(_ request: BackendCloudAccountRequest) throws -> BackendCloudAccountResponse { throw Failure.injected }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> ArrivalHTTPResponse { throw Failure.injected }
  }
  private static func context(root: URL, activation: Activation) async throws -> BackendArrivalComposition.AttachmentContext {
    let url = try #require(URL(string: "https://g12.test/v1")), issuer = "https://issuer.test/auth/v1"
    let configuration = try CloudAccountConfiguration(baseURL: url, issuer: issuer,
      websiteStartURL: #require(URL(string: "https://g12.test/start")), storeAuthURL: #require(URL(string: issuer)),
      publishableKey: "scratch-public", deviceLabel: "Scratch Mac", appVersion: "scratch", environment: .fixture)
    let identity = BackendCloudAccountIdentity(configuration: configuration, store: .init(read: { nil }, write: { _ in }, remove: {}), http: NoHTTP())
    let seconds = Int64(Date().timeIntervalSince1970)
    let payload = CloudValue(.object([.init("iss", .string(issuer)), .init("sub", .string(subject)), .init("role", .string("authenticated")),
      .init("aud", .string("authenticated")), .init("iat", .number(Double(seconds))), .init("exp", .number(Double(seconds + 3600))),
      .init("session_id", .string(UUID().uuidString.lowercased()))]))
    try await identity.install(.init(accessToken: "scratch." + BackendCloudAccountIdentity.base64(CloudWire.canonical(payload)) + ".scratch",
      refreshToken: "scratch-refresh", expiresAt: (seconds + 3600) * 1000, user: .init(id: subject, displayName: "Scratch"), capabilities: .closed))
    let registration = try await identity.deviceRegistration()
    let capabilities = ArrivalCapabilities(requestId: UUID().uuidString.lowercased(), protocolName: CloudArrivalWire.protocolName,
      enabled: activation != .off, storageEntitled: activation != .free,
      formats: activation == .legacyFormats ? ["unknown-format"] : [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
      maxPartBytes: try .init(Int64(CloudArrivalWire.maximumPartBytes)), maxParts: 10_000, transfersPerDevice: 8,
      transfersPerAccount: 32, openUploadsPerDevice: 16, controlBodyBytes: CloudArrivalWire.maximumControlBytes,
      storageLimitBytes: try .init(1_000_000), storedBytes: .zero, reservedBytes: .zero,
      unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
    let cloudSubject = CloudSubject(issuer: issuer, sub: subject)
    let endpoint = try CloudSyncEndpoint(base: url, environment: .test, objectHosts: ["g12.test"])
    let transport = try CloudArrivalTransport(endpoint: endpoint, subject: cloudSubject, auth: identity, http: NoHTTP())
    let local = BackendCloudSecretsProtectedStore(subject: cloudSubject, deviceId: registration.deviceId,
      read: { nil }, write: { _ in }, archiveRead: { _ in nil })
    let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: cloudSubject, device: registration,
      sessionId: UUID().uuidString.lowercased(), capabilities: capabilities, transport: transport,
      brain: { _ in key }, local: local, approved: { false })
    let records = BackendArrivalComposition.Records(resolve: { _, _ in throw Failure.injected }, current: { true }, keyEpoch: { 1 }, disposition: { _ in .required })
    let engine = try BackendArrivalComposition.Engine(subject: subject, directory: root, transport: transport, unlock: unlock, records: records)
    return .init(subject: subject, device: registration, directory: root, capabilities: capabilities,
      transport: transport, engine: engine, lifetime: .init(), current: { true })
  }
}
