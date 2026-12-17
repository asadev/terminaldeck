import CryptoKit
import Darwin
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

private typealias Fixture = ArrivalG41Fixture

/// Write-only owner tests. All paths, keys, device identities, native operations and service
/// publications are synthetic. The receiver, signing keeper, writer fences and codecs are real.
@Suite(.serialized)
final class ArrivalG41Tests: @unchecked Sendable {
  @Test func constructionDoesNotReadOrCreateCustody() throws {
    let f = try Fixture()
    defer { f.clean() }
    #expect(f.store.pointerWrites == 0)
    #expect(f.store.pointerReads == 0)
    #expect(f.base.native.events.isEmpty)
  }

  @Test func completeZeroCatalogIsDifferentFromFailedInventory() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let zero = try await f.service.catalog([])
    try await f.custody.arrivalAdoptCatalog(zero)
    let before = try f.store.pointer()
    let incomplete = try await f.service.catalog([], generation: 2, complete: false)
    await #expect(throws: BackendNativeSigningOwner.Failure.verification) { try await f.custody.arrivalAdoptCatalog(incomplete) }
    #expect(try f.store.pointer() == before)
    #expect(try await f.custody.manual.contents().isEmpty)
  }

  @Test func exactSignedSlicesSurviveAdoptionAndKeeperRestart() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    let original = try await f.entry(value)
    let signed = try await f.service.packed(original, body: f.body(value))
    let index = try await f.service.catalog([signed])
    try await f.custody.arrivalAdoptCatalog(index)
    let reopened = try f.reopen()
    #expect(try await reopened.arrivalW8Item(signed)?.id == value.identity.recordId)
    guard case .done = try await reopened.arrivalW8Perform(.catalog([signed]), lease: f.lease) else {
      Issue.record("Exact adopted catalog was not available after reopen")
      return
    }
    let changed = Fixture.withSlices(original, [])
    await #expect(throws: BackendNativeSigningOwner.Failure.unavailable(.publicationContext)) {
      _ = try await reopened.arrivalW8Perform(.catalog([changed]), lease: f.lease)
    }
  }

  @Test func sameGenerationWithChangedOriginalIsRefusedWithoutWriting() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.custody.arrivalAdoptCatalog(f.service.catalog([f.entry(value)]))
    let before = try f.store.pointer()
    let other = try f.profile(bytes: Data([9]), version: Fixture.second)
    let conflicting = try await f.service.catalog([f.entry(other)])
    await #expect(throws: BackendNativeSigningOwner.Failure.changed) { try await f.custody.arrivalAdoptCatalog(conflicting) }
    #expect(try f.store.pointer() == before)
  }

  @Test func wrongAccountCatalogCannotReadNamesOrChangeCustody() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let foreign = try await f.service.catalog([f.entry(f.profile())], subject: Fixture.foreignSubject)
    await #expect(throws: BackendNativeSigningOwner.Failure.verification) { try await f.custody.arrivalAdoptCatalog(foreign) }
    #expect(f.store.pointerWrites == 0)
    #expect(await f.service.nameReads == 0)
  }

  @Test func knownOriginalLabelsAndAuthenticatedAuthorsPersistInVersions() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let first = try f.profile(author: Fixture.remote, parents: [])
    f.store.setLabel("Release signing profile", for: first)
    try await f.custody.arrivalAdoptCatalog(f.service.catalog([f.entry(first)]))
    let next = try f.profile(version: Fixture.second, author: Fixture.remote, parents: [first.identity.versionId], at: 90)
    f.store.setLabel("Renewed release profile", for: next)
    try await f.custody.arrivalAdoptCatalog(f.service.catalog([f.entry(first), f.entry(next)], generation: 2))
    let reopened = try f.reopen()
    let rows = try await reopened.manual.contents()
    let row = try #require(rows.first)
    #expect(row.name == "Renewed release profile")
    #expect(row.changedBy == "Remote work Mac")
    #expect(row.versions.count == 1)
    #expect(row.versions.first?.device == "Remote work Mac")
    #expect(row.versions.first?.title == "Release signing profile")
    let originalDisplay = try await reopened.arrivalDisplay(f.entry(first))
    #expect(originalDisplay.label == "Release signing profile")
    #expect(originalDisplay.author == "Remote work Mac")
    #expect(try await reopened.manual.open(first.identity.recordId, first.identity.versionId) == Data([1, 2, 3]))
  }

  @Test func catalogWithoutAuthenticatedRemoteNameDoesNotInventAnAuthor() async throws {
    let f = try Fixture()
    defer { f.clean() }
    await f.service.setRemoteName(nil)
    let value = try f.profile(author: Fixture.remote)
    try await f.custody.arrivalAdoptCatalog(f.service.catalog([f.entry(value)]))
    #expect(try await f.custody.manual.contents().first?.changedBy == "Unknown author")
  }

  @Test func localDeleteRetainsIntentBeforeAnyRemovalOrServiceAcceptance() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    let path = try f.managed(value)
    let pending = try await f.remove(value, scope: .everywhere)
    #expect(FileManager.default.fileExists(atPath: path))
    #expect(pending.intent.group == Fixture.group)
    #expect(pending.publicationReceipt == nil)
    #expect(try await f.custody.binGroups().isEmpty)
    #expect(await f.service.acknowledgements.isEmpty)
  }

  @Test func recordPublicationSurvivesCrashBeforePublishedAndAcknowledgement() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    let pending = try await f.remove(value, scope: .everywhere)
    let receipt = try await f.service.publish(pending)
    _ = try await f.custody.arrivalW8Perform(.recordPublication(pending, receipt), lease: f.lease)
    #expect(FileManager.default.fileExists(atPath: try f.managed(value)))
    let reopened = try f.reopen()
    let retry = try #require(try await f.pending(reopened).first)
    #expect(retry.entries == pending.entries)
    #expect(retry.publicationReceipt == receipt)
    let verified = try await f.service.verified(receipt)
    _ = try await BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(verified) {
      try await reopened.arrivalW8Perform(.published(retry, receipt), lease: f.lease)
    }
    #expect(!FileManager.default.fileExists(atPath: try f.managed(value)))
    #expect(try await f.pending(reopened).isEmpty)
    #expect(await f.service.acknowledgements == [receipt.requestId + ":" + BackendArrivalB4SigningCustody.arrivalOwnerId])
  }

  @Test func crashAfterOwnerRetentionBeforeAckReplaysExactReceipt() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    let pending = try await f.remove(value, scope: .cloud)
    let receipt = try await f.service.publish(pending)
    await f.service.failAcknowledgement(true)
    await #expect(throws: ArrivalFailure.unavailable) { try await f.custody.arrivalRecordPublication(receipt, requestId: receipt.requestId) }
    #expect(FileManager.default.fileExists(atPath: try f.managed(value)))
    let reopened = try f.reopen()
    await f.service.failAcknowledgement(false)
    try await reopened.arrivalRecordPublication(receipt, requestId: receipt.requestId)
    #expect(try await f.pending(reopened).isEmpty)
    #expect(try await reopened.notHere().first?.mark == .onlyOnThisMac)
  }

  @Test func crashAfterServiceAckBeforeLocalAckMarkerRepeatsOnlyOwnAck() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    let pending = try await f.remove(value, scope: .cloud)
    let receipt = try await f.service.publish(pending)
    await f.service.afterAck { f.store.failNextWrite() }
    await #expect(throws: BackendNativeSigningOwner.Failure.io) { try await f.custody.arrivalRecordPublication(receipt, requestId: receipt.requestId) }
    await f.service.afterAck({})
    let reopened = try f.reopen()
    try await reopened.arrivalRecordPublication(receipt, requestId: receipt.requestId)
    #expect(await f.service.acknowledgements.count == 2)
    #expect(await f.service.acknowledgements.allSatisfy { $0.hasSuffix(":" + BackendArrivalB4SigningCustody.arrivalOwnerId) })
    #expect(try await f.pending(reopened).isEmpty)
  }

  @Test func wrongRequestReceiptCannotClearPendingOrRemoveCopies() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    let pending = try await f.remove(value, scope: .everywhere)
    let receipt = try await f.service.publish(pending)
    await #expect(throws: BackendNativeSigningOwner.Failure.verification) {
      try await f.custody.arrivalRecordPublication(receipt, requestId: UUID().uuidString.lowercased())
    }
    #expect(try await f.pending(f.custody).first?.entries == pending.entries)
    #expect(FileManager.default.fileExists(atPath: try f.managed(value)))
  }

  @Test func acceptedUnrelatedActionCannotBeSubstitutedForPending() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    let pending = try await f.remove(value, scope: .everywhere)
    let actor = f.actor(group: Fixture.otherGroup)
    let intent = actor.intent(place: value.identity.recordId, scope: .cloud)
    let other = try BackendArrivalB9KeeperTransactions.pending(entries: [f.entry(value)], intent: intent)
    let receipt = try await f.service.publish(other)
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) {
      _ = try await f.custody.arrivalW8Perform(.recordPublication(pending, receipt), lease: f.lease)
    }
    #expect(FileManager.default.fileExists(atPath: try f.managed(value)))
    #expect(await f.service.acknowledgements.isEmpty)
  }

  @Test func changedExpectedHeadTerminallySupersedesOnlyItsPendingGroup() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let first = try f.profile(parents: [])
    try await f.place(first)
    _ = try await f.remove(first, scope: .everywhere)
    let other = try f.profile(record: Fixture.otherRecord, version: Fixture.otherVersion, parents: [])
    try await f.place(other)
    _ = try await f.remove(other, scope: .cloud, group: Fixture.otherGroup)
    let newer = try f.profile(bytes: Data([8]), version: Fixture.second, parents: [first.identity.versionId], at: 1)
    try await f.custody.arrivalAdoptCatalog(f.service.catalog([f.entry(first), f.entry(newer), f.entry(other)]))
    let reopened = try f.reopen()
    let remaining = try await f.pending(reopened)
    #expect(remaining.map(\.intent.group) == [Fixture.otherGroup])
    #expect(FileManager.default.fileExists(atPath: try f.managed(first)))
    #expect(try await reopened.binGroups().isEmpty)
    #expect(await f.service.acknowledgements.isEmpty)
  }

  @Test func ancestryWinsOverAnOlderClockDuringCatalogAdoption() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let first = try f.profile(parents: [], at: 500)
    let child = try f.profile(version: Fixture.second, parents: [first.identity.versionId], at: 1)
    f.store.setLabel("Child", for: child)
    try await f.custody.arrivalAdoptCatalog(f.service.catalog([f.entry(first), f.entry(child)]))
    #expect(try await f.custody.manual.contents().first?.name == "Child")
  }

  @Test func activeNativeSigningPortsUseTheSameEncryptedKeeper() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let record = try f.signing()
    f.store.setLabel("Synthetic developer signing identity", for: .signing(record))
    let owner = try f.nativeOwner()
    let ports = await owner.signingPorts()
    let placement = await BackendArrivalSigning.importIdentity(record, ports: ports.place)
    #expect(placement.outcome == .applied)
    #expect(f.base.native.events.contains("import"))
    let reopened = try f.reopen()
    #expect(try await reopened.manual.contents().first?.name == "Synthetic developer signing identity")
    #expect(try await reopened.manual.open(record.identity.recordId, nil) == f.base.native.archive)
    #expect(try await reopened.arrivalPendingWrites().isEmpty)
  }

  @Test func accountBoundPointerCannotBeReopenedUnderAnotherSubject() async throws {
    let f = try Fixture()
    defer { f.clean() }
    try await f.custody.retain(f.profile())
    let arrival = try #require(f.environment.arrival)
    let foreign = BackendArrivalB4SigningCustody.ArrivalIntegration(subject: Fixture.foreignSubject,
      account: arrival.account, attachment: arrival.attachment, authorName: arrival.authorName,
      sealMaterial: arrival.sealMaterial, readMaterial: arrival.readMaterial, retain: arrival.retain, register: arrival.register,
      recover: arrival.recover, retainedParent: arrival.retainedParent, historical: arrival.historical, verified: arrival.verified,
      accepted: arrival.accepted, acknowledge: arrival.acknowledge, release: arrival.release)
    let old = f.environment
    let environment = BackendArrivalB4SigningCustody.Environment(device: old.device, deviceName: old.deviceName,
      paths: old.paths, pointer: old.pointer, seal: old.seal, open: old.open, check: old.check,
      enabled: old.enabled, writer: old.writer, configuredRoots: old.configuredRoots,
      serviceTime: old.serviceTime, changed: old.changed, arrival: foreign, originalLabel: old.originalLabel)
    let wrong = BackendArrivalB4SigningCustody(environment: environment)
    let before = try f.store.pointer()
    await #expect(throws: BackendNativeSigningOwner.Failure.verification) { _ = try await wrong.manual.contents() }
    #expect(try f.store.pointer() == before)
  }

  @Test(arguments: [0, 1, 2])
  func offLegacyAndFreeDiscoveryNeverConstructSigningOwners(mode: Int) async throws {
    let http = Fixture.GateHTTP(mode: mode)
    let endpoint = try CloudSyncEndpoint(base: #require(URL(string: "https://signing-g41.test/v1")),
      environment: .test, objectHosts: ["signing-g41.test"])
    let transport = try CloudArrivalTransport(endpoint: endpoint,
      subject: .init(issuer: "https://signing-g41.test/auth/v1", sub: Fixture.subject), auth: Fixture.Auth(), http: http,
      switches: .init(arrivalV2: mode != 0), discoverFromService: mode != 0,
      expectedDeviceId: ArrivalB4Fixture.device, clock: { Fixture.now })
    let composition = BackendArrivalComposition(transport: transport, current: { true }, makeEngine: { _, _ in
      await http.noteConstruction()
      throw ArrivalFailure.unavailable
    })
    #expect(try await composition.discover() == .legacy)
    #expect(await http.ownerConstructions == 0)
    #expect(await http.paths == (mode == 0 ? [] : ["/v1/arrival/capabilities"]))
    await composition.stop()
  }

  @Test func absentPublicationOwnerRefusesInsteadOfPretendingComplete() async throws {
    let f = try Fixture(integrated: false)
    defer { f.clean() }
    let index = try await f.service.catalog([])
    await #expect(throws: BackendNativeSigningOwner.Failure.unavailable(.publicationContext)) { try await f.custody.arrivalAdoptCatalog(index) }
    #expect(f.store.pointerWrites == 0)
  }

  @Test(arguments: [false, true])
  func offChoiceIsIntentionalAbsenceAndNeverAuthorsDeletion(integrated: Bool) async throws {
    let f = try Fixture(integrated: integrated)
    defer { f.clean() }
    let value = try f.profile()
    try await f.custody.retain(value)
    f.store.enabled = false
    #expect(try await f.custody.disposition(value) == .syncOff)
    #expect(try await f.pending(f.custody).isEmpty)
    #expect(await f.service.acknowledgements.isEmpty)
    #expect(f.base.native.events.isEmpty)
  }

  @Test(arguments: [false, true])
  func accountAndAttachmentCancellationAtFinalWriterPreventPointerCommit(attachment: Bool) async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    f.store.beforeWriter { if attachment { f.attachment.invalidate() } else { f.account.invalidate() } }
    await #expect(throws: CancellationError.self) { try await f.custody.retain(value) }
    #expect(f.store.pointerWrites == 0)
    #expect(f.base.native.events.isEmpty)
  }

  @Test func revokedOriginalGrantAtFinalCommitCannotRecordDeletion() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.custody.retain(value)
    let entry = try await f.entry(value)
    let item = try #require(try await f.custody.arrivalW8Item(entry))
    let denied = BackendArrivalW8Delete.Lease(account: f.account, attachment: f.attachment, allowed: { _ in false })
    await #expect(throws: BackendArrivalW8Delete.Failure.changed) {
      _ = try await f.custody.arrivalW8Perform(.delete([item], [entry], .everywhere, f.actor()), lease: denied)
    }
    #expect(try await f.pending(f.custody).isEmpty)
  }

  @Test func interruptedWriteRequiresExactNativeSettlementAndKeepsOriginal() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.custody.retain(value)
    let witness = f.base.root.appendingPathComponent("synthetic-native-receipt")
    await #expect(throws: BackendNativeSigningOwner.Failure.io) {
      _ = try await f.custody.commitPlacement(value) {
        try Data("written".utf8).write(to: witness)
        throw BackendNativeSigningOwner.Failure.io
      }
    }
    let pending = try #require(try await f.custody.arrivalPendingWrites().first)
    let reopened = try f.reopen()
    try await reopened.arrivalSettleWrite(attemptId: pending.id, value: value, written: true) {
      guard try Data(contentsOf: witness) == Data("written".utf8) else { throw BackendNativeSigningOwner.Failure.verification }
    }
    #expect(try await reopened.arrivalPendingWrites().isEmpty)
    #expect(try await reopened.manual.open(value.identity.recordId, nil) == Data([1, 2, 3]))
  }

  @Test func failedNativeSettlementCannotConvertUncertaintyIntoNeverWritten() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.custody.retain(value)
    await #expect(throws: BackendNativeSigningOwner.Failure.io) {
      _ = try await f.custody.commitPlacement(value) { throw BackendNativeSigningOwner.Failure.io }
    }
    let pending = try #require(try await f.custody.arrivalPendingWrites().first)
    let before = try f.store.pointer()
    await #expect(throws: BackendNativeSigningOwner.Failure.verification) {
      try await f.custody.arrivalSettleWrite(attemptId: pending.id, value: value, written: false) {
        throw BackendNativeSigningOwner.Failure.verification
      }
    }
    #expect(try f.store.pointer() == before)
    #expect(try await f.custody.arrivalPendingWrites().count == 1)
  }

  @Test func settlementForWrongOriginalOrAttemptCannotClearAnotherWrite() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.custody.retain(value)
    await #expect(throws: BackendNativeSigningOwner.Failure.io) {
      _ = try await f.custody.commitPlacement(value) { throw BackendNativeSigningOwner.Failure.io }
    }
    let other = try f.profile(version: Fixture.second)
    await #expect(throws: BackendNativeSigningOwner.Failure.changed) {
      try await f.custody.arrivalSettleWrite(attemptId: UUID().uuidString.lowercased(), value: other, written: true, verifyNativeReceipt: {})
    }
    #expect(try await f.custody.arrivalPendingWrites().count == 1)
  }

  @Test func successfulWriteThenHandDeleteKeepsLastingLocalMark() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    try FileManager.default.removeItem(atPath: f.managed(value))
    #expect(try await f.custody.disposition(value) == .notOnThisDevice)
    let reopened = try f.reopen()
    #expect(try await reopened.disposition(value) == .notOnThisDevice)
    #expect(try await f.pending(reopened).isEmpty)
  }

  @Test func neverLocalRestoreCallsVerifiedHistoricalRecoveryAndRegistersBody() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile(author: Fixture.remote, parents: [])
    f.store.setLabel("Original profile", for: value)
    let entry = try await f.entry(value)
    _ = try await f.service.catalog([entry])
    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: [entry],
      intent: f.actor().intent(place: value.identity.recordId, scope: .everywhere))
    _ = try await f.service.publish(pending)
    guard case .entries(let restored) = try await f.custody.arrivalW8Perform(.restore([entry], pending.entries, Fixture.group), lease: f.lease) else {
      Issue.record("Restore did not return authored entries")
      return
    }
    #expect(await f.service.recovered == [entry])
    #expect(restored.count == 1)
    #expect(restored.first?.parents.contains(value.identity.versionId) == true)
    #expect(restored.first?.parents.contains(pending.entries[0].versionId) == true)
    #expect(await f.service.registered.map(\.recordId) == [entry.recordId])
    #expect(FileManager.default.fileExists(atPath: try f.managed(value)))
    #expect(try await f.custody.manual.contents().first?.name == "Original profile")
  }

  @Test func neverLocalRemovalConsumesCatalogContextBeforeNativeCallbacks() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile(author: Fixture.remote)
    let entry = try f.entry(value)
    _ = try await f.service.catalog([entry])
    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: [entry],
      intent: f.actor().intent(place: value.identity.recordId, scope: .everywhere))
    let receipt = try await f.service.publish(pending)
    let verified = try await f.service.verified(receipt)
    try await f.custody.arrivalAdoptCatalog(verified)
    let removal = try #require(pending.entries.first)
    #expect(try await f.custody.arrivalW8Item(removal)?.id == entry.recordId)
    guard case .receipt(let placed) = try await f.custody.arrivalW8Perform(
      .removeVerified(removal, BackendArrivalW8Delete.intent(removal), receipt.generation, receipt.committedAt), lease: f.lease) else {
      Issue.record("Never-local removal did not settle")
      return
    }
    #expect(placed.versionId == removal.versionId)
    #expect(await f.service.recovered == [entry])
    #expect(f.base.native.events.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: try f.managed(value)))
    #expect(try await f.custody.manual.open(entry.recordId, nil) == Data([1, 2, 3]))
  }

  @Test func fabricatedReceiveTimeCannotAuthorizeRemovalOrHistoricalRead() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    let entry = try f.entry(value)
    _ = try await f.service.catalog([entry])
    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: [entry],
      intent: f.actor().intent(place: value.identity.recordId, scope: .everywhere))
    let receipt = try await f.service.publish(pending)
    try await f.custody.arrivalAdoptCatalog(f.service.verified(receipt))
    let removal = try #require(pending.entries.first)
    let intent = try BackendArrivalW8Delete.intent(removal)
    let before = try f.store.pointer()
    await #expect(throws: BackendNativeSigningOwner.Failure.verification) {
      _ = try await f.custody.arrivalW8Perform(.removeVerified(removal, intent, receipt.generation, receipt.committedAt + 1), lease: f.lease)
    }
    #expect(try f.store.pointer() == before)
    #expect(await f.service.recovered.isEmpty)
  }

  @Test func failedRestoreRegistrationIsDurablyRetriedWithoutAnotherRevision() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    let pending = try await f.remove(value, scope: .cloud)
    let receipt = try await f.service.publish(pending)
    try await f.custody.arrivalRecordPublication(receipt, requestId: receipt.requestId)
    let item = try #require(try await f.custody.notHere().first?.item)
    await f.service.failRegistration(true)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await f.custody.bringBack([item], to: .cloud) }
    let reopened = try f.reopen()
    let before = try #require(try await reopened.manual.contents().first)
    await f.service.failRegistration(false)
    _ = try await f.pending(reopened)
    let after = try #require(try await reopened.manual.contents().first)
    #expect(after.changedAt == before.changedAt)
    #expect(after.versions.map(\.id) == before.versions.map(\.id))
    #expect(await f.service.registered.count == 1)
  }

  @Test func neverWrittenSettlementDoesNotBecomeHandDeletion() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.custody.retain(value)
    await #expect(throws: BackendNativeSigningOwner.Failure.io) {
      _ = try await f.custody.commitPlacement(value) { throw BackendNativeSigningOwner.Failure.io }
    }
    let write = try #require(try await f.custody.arrivalPendingWrites().first)
    let witness = f.base.root.appendingPathComponent("native-never-entered-receipt")
    try Data("never-written".utf8).write(to: witness)
    try await f.custody.arrivalSettleWrite(attemptId: write.id, value: value, written: false) {
      guard try Data(contentsOf: witness) == Data("never-written".utf8) else { throw BackendNativeSigningOwner.Failure.verification }
    }
    let reopened = try f.reopen()
    #expect(try await reopened.disposition(value) == .required)
    #expect(try await reopened.notHere().isEmpty)
    #expect(try await reopened.arrivalPendingWrites().isEmpty)
  }

  @Test func newerLiveHeadRefusesNeverLocalRestoreBeforeHistoryAccess() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    let entry = try await f.entry(value)
    await #expect(throws: BackendNativeSigningOwner.Failure.changed) {
      _ = try await f.custody.arrivalW8Perform(.restore([entry], [entry], Fixture.group), lease: f.lease)
    }
    #expect(await f.service.historyReads == 0)
    #expect(await f.service.recovered.isEmpty)
  }

  @Test func everywhereRemovalOnlyTouchesAppManagedProfileCopy() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    let external = URL(fileURLWithPath: try f.base.paths.project(value.file))
    let original = Data("external original".utf8)
    try original.write(to: external)
    try await f.place(value)
    let pending = try await f.remove(value, scope: .everywhere)
    let receipt = try await f.service.publish(pending)
    try await f.custody.arrivalRecordPublication(receipt, requestId: receipt.requestId)
    #expect(try Data(contentsOf: external) == original)
    #expect(!FileManager.default.fileExists(atPath: try f.managed(value)))
    #expect(f.base.native.events.isEmpty)
  }

  @Test func cloudOnlyPurgePreservesKeptCopyAndReAdmitsThroughCommonSource() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    let pending = try await f.remove(value, scope: .cloud)
    let receipt = try await f.service.publish(pending)
    try await f.custody.arrivalRecordPublication(receipt, requestId: receipt.requestId)
    let item = try #require(try await f.custody.notHere().first?.item)
    try await f.custody.deleteForGood([item])
    #expect(FileManager.default.fileExists(atPath: try f.managed(value)))
    #expect(try await f.custody.notHere().first?.item == item)
    #expect(try await f.custody.manual.contents().first?.localMark == .onlyOnThisMac)
    _ = try await f.custody.bringBack([item], to: .cloud)
    #expect(await f.service.registered.count == 1)
    #expect(try await f.custody.notHere().isEmpty)
    #expect(await f.service.released.isEmpty)
  }

  @Test(arguments: [0, 1, 2, 3, 4, 7, 1025])
  func packageRangesMatchCanonicalOriginalAtUnalignedBoundaries(length: Int) async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile(bytes: Data((0..<length).map { UInt8($0 % 251) }))
    let ranges = try BackendArrivalB4PackageRanges(value: value, read: { try f.store.range($0, offset: $1, maximum: $2) })
    let material = try #require(value.materials.first)
    let package = try BackendArrivalW3Keys.Package(value: value, materials: [.init(sealed: material, bytes: f.store.open(material))])
    let expected = try CloudWire.canonical(package)
    var actual = Data()
    var offset: Int64 = 0
    while offset < ranges.count {
      let bytes = try await ranges.read(offset: offset, maximumBytes: 7)
      #expect(!bytes.isEmpty)
      actual.append(bytes)
      offset += Int64(bytes.count)
    }
    #expect(actual == expected)
    let entry = try await ranges.entry()
    #expect(entry.rawSha256 == CloudSyncBytes.hash(expected))
    #expect(entry.rawBytes.value == Int64(expected.count))
  }

  @Test func boundedCaptureAcceptsProfileBeyondLegacySmallReaderBoundary() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    guard case .provisioning(let record) = value else { throw ArrivalFailure.invalidLayout }
    let bytes = Data(repeating: 41, count: 9 * 1024 * 1024 + 17)
    try bytes.write(to: URL(fileURLWithPath: f.base.paths.project(value.file)))
    let owner = try f.nativeOwner()
    let ports = await owner.provisioningPorts()
    let captured = try await ports.capture.keys.seal(record.key.location)
    #expect(captured.rawBytes == Int64(bytes.count))
    #expect(captured.rawSha256 == CloudSyncBytes.hash(bytes))
    #expect(try f.store.range(captured, offset: Int64(bytes.count - 17), maximum: 17) == Data(bytes.suffix(17)))
    #expect(f.base.native.events.isEmpty)
  }

  @Test func pinnedProfileRejectsReplacedNameInsteadOfAcceptingMatchingLength() throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    let file = URL(fileURLWithPath: try f.base.paths.project(value.file))
    try Data([1, 2, 3]).write(to: file)
    let disk = try BackendArrivalB4SigningDisk(paths: f.base.paths)
    let pinned = try disk.pin(file.path)
    try FileManager.default.removeItem(at: file)
    try Data([4, 5, 6]).write(to: file)
    #expect(throws: BackendNativeSigningOwner.Failure.changed) { _ = try pinned.read(offset: 0, maximum: 3) }
    #expect(try Data(contentsOf: file) == Data([4, 5, 6]))
  }

  @Test func rangeReaderRejectsEchoedDescriptorAndTruncatedMaterial() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    let ranges = try BackendArrivalB4PackageRanges(value: value, read: { _, _, count in Data(repeating: 9, count: count) })
    await #expect(throws: ArrivalFailure.checksumMismatch) { _ = try await ranges.entry() }
    let truncated = try BackendArrivalB4PackageRanges(value: value, read: { _, _, _ in Data() })
    await #expect(throws: ArrivalFailure.checksumMismatch) { _ = try await truncated.entry() }
  }

  @Test func forgedCatalogSubsetCannotAdoptUnsuppliedOriginal() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    let entry = try await f.entry(value)
    await #expect(throws: BackendNativeSigningOwner.Failure.unavailable(.publicationContext)) {
      _ = try await f.custody.arrivalW8Perform(.catalog([entry]), lease: f.lease)
    }
    #expect(f.store.pointerWrites == 0)
  }

  @Test func manualBinRefusalOccursBeforeHistoryAndOwnerAccess() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let coordinator = BackendArrivalW8Delete(subject: Fixture.subject, deviceId: ArrivalB4Fixture.device, lifetime: f.account,
      ports: .init(check: {}, syncEnabled: { _ in true }, mark: { _, _ in nil }, target: { _ in nil },
        owners: { throw ArrivalFailure.unavailable }, manuals: { throw ArrivalFailure.unavailable },
        history: { _, _ in throw ArrivalFailure.unavailable }, publish: { _, _ in throw ArrivalFailure.unavailable },
        sourceChanged: { _ in }, macName: { _ in "Synthetic Mac" }))
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await coordinator.retainedGroups(projectId: nil, allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await coordinator.putBack(Fixture.group, projectId: nil, allowBin: false) }
    #expect(await f.service.historyReads == 0)
    await coordinator.stop()
    #expect(f.store.pointerWrites == 0)
  }

  @Test func cancelledAttachmentDoesNotDrainAnotherOwnersSharedStageOrSubscriptions() async throws {
    let f = try Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.custody.retain(value)
    let stage = try ArrivalPinnedRangeStage(directory: f.base.root.appendingPathComponent("shared-stage"),
      subject: Fixture.subject, unlock: Fixture.Unlock(key: Data(repeating: 41, count: 32)), lifetime: f.account)
    let bytes = Data([3])
    let original = ArrivalPinnedRangeStage.Original(sourceId: "another-owner", originalId: UUID().uuidString.lowercased(),
      rawBytes: 1, rawSha256: CloudSyncBytes.hash(bytes), storageClass: .secrets, keyEpoch: 1)
    let handle = try await stage.begin(original)
    let index = try await f.service.catalog([f.entry(value)])
    f.attachment.invalidate()
    await #expect(throws: CancellationError.self) { try await f.custody.arrivalRetainHistorical(f.entry(value), index: index) }
    #expect(await f.service.recovered.isEmpty)
    #expect(await f.service.registered.isEmpty)
    // The signing keeper acquires no subscription or stage handle. g53 owns their drain;
    // a retired signing attachment must not call stop/drain on that shared account owner.
    try await stage.accept(stageId: handle, offset: 0, bytes: bytes)
    #expect(try await stage.finish(stageId: handle) == original)
    #expect(try await stage.read(stageId: handle, offset: 0, maximumBytes: 1) == bytes)
    try await stage.abandon(stageId: handle)
    await stage.drain()
  }
}

// Shared with B4 so its final-write regression uses the existing publication-capable keeper.
final class ArrivalG41Fixture: @unchecked Sendable {
  static let subject = "41000000-0000-4000-8000-000000000001"
  static let foreignSubject = "41000000-0000-4000-8000-000000000002"
  static let remote = "41000000-0000-4000-8000-000000000003"
  static let second = "41000000-0000-4000-8000-000000000004"
  static let otherRecord = "41000000-0000-4000-8000-000000000005"
  static let otherVersion = "41000000-0000-4000-8000-000000000006"
  static let group = "41000000-0000-4000-8000-000000000007"
  static let otherGroup = "41000000-0000-4000-8000-000000000008"
  static let now: Int64 = 1_800_000_000_000
  let base: ArrivalB4Fixture
  let store: Store
  let service: Service
  let environment: BackendArrivalB4SigningCustody.Environment
  let custody: BackendArrivalB4SigningCustody
  let account: CloudArrivalWriteLifetime
  let attachment: CloudArrivalWriteLifetime
  let deleteAttachment = CloudArrivalWriteLifetime()
  private let lock = NSLock()
  private var owners: [BackendNativeSigningOwner] = []
  var lease: BackendArrivalW8Delete.Lease { .init(account: account, attachment: deleteAttachment) }

  init(integrated: Bool = true) throws {
    let base = try ArrivalB4Fixture()
    self.base = base
    let store = try Store(root: base.root.appendingPathComponent("g41-encrypted-custody"))
    self.store = store
    let service = Service(store: store)
    self.service = service
    account = base.account
    attachment = base.attachment
    let arrival = BackendArrivalB4SigningCustody.ArrivalIntegration(subject: Self.subject,
      account: base.account, attachment: base.attachment,
      authorName: { await service.authorName($0) },
      sealMaterial: { count, read in
        var bytes = Data()
        while Int64(bytes.count) < count {
          let chunk = try read(Int64(bytes.count), CloudWire.maximumPlainChunkBytes)
          guard !chunk.isEmpty else { throw ArrivalFailure.checksumMismatch }
          bytes.append(chunk)
        }
        return try store.seal(bytes)
      },
      readMaterial: { try store.range($0, offset: $1, maximum: $2) },
      retain: { try await service.retain($0, read: $1) },
      register: { try await service.register($0, original: $1) },
      recover: { try await service.recover($0, index: $1) },
      retainedParent: { try await service.retainedParent($0) }, historical: { try await service.historical($0) },
      verified: { try await service.verified($0) },
      accepted: { await service.accepted($0) },
      acknowledge: { try await service.acknowledge($0, owner: $1) },
      release: { await service.release($0) })
    let environment = BackendArrivalB4SigningCustody.Environment(device: ArrivalB4Fixture.device,
      deviceName: "Local work Mac", paths: base.paths,
      pointer: .init(read: { try store.pointer() }, write: { try store.writePointer($0) }),
      seal: { try store.seal($0) }, open: { try store.open($0) },
      check: { try base.account.check(); try base.attachment.check() }, enabled: { store.enabled },
      writer: { _, _, operation in
        store.beforeWrite()
        if let lease = BackendArrivalB4SigningCustody.currentDeleteLease {
          guard lease.account === base.account else { throw CancellationError() }
          try lease.withMutation {
            try NativeArrivalB4Signing.finalMutationUnderAccount(base.account, operation: operation)
          }
        } else if BackendArrivalW3Keys.mutationAuthority != nil {
          try BackendArrivalW3Keys.withCurrentOwnerMutation(operation)
        } else { try base.account.withMutation(operation) }
      }, configuredRoots: base.environment.configuredRoots, serviceTime: { Self.now },
      arrival: integrated ? arrival : nil, originalLabel: { store.label($0) })
    self.environment = environment
    custody = BackendArrivalB4SigningCustody(environment: environment)
    let owner = try BackendNativeSigningOwner(paths: base.paths, operations: base.native, custody: custody,
      access: .init(seal: environment.seal, open: environment.open, check: environment.check, capture: { try $0() }))
    try custody.bindNativeOwner(owner)
    owners.append(owner)
  }
  func clean() { base.cleanup() }
  func reopen() throws -> BackendArrivalB4SigningCustody {
    let custody = BackendArrivalB4SigningCustody(environment: environment)
    let owner = try BackendNativeSigningOwner(paths: base.paths, operations: base.native, custody: custody,
      access: .init(seal: environment.seal, open: environment.open, check: environment.check, capture: { try $0() }))
    try custody.bindNativeOwner(owner)
    lock.withLock { owners.append(owner) }
    return custody
  }
  func nativeOwner() throws -> BackendNativeSigningOwner {
    try lock.withLock { try #require(owners.first) }
  }
  func signing() throws -> BackendArrivalSigning.Record {
    .init(identity: .init(recordId: ArrivalB4Fixture.record, versionId: ArrivalB4Fixture.version,
      parents: [], originDeviceId: ArrivalB4Fixture.device, modifiedAt: 100), file: base.source,
      kind: .signingIdentity, sealed: try store.seal(base.native.archive), password: try store.seal(Data("synthetic password".utf8)),
      certificateSha256: CloudSyncBytes.hash(base.native.leaf),
      certificateSha1: Insecure.SHA1.hash(data: base.native.leaf).map { String(format: "%02x", $0) }.joined(), keyEpoch: 1)
  }
  func profile(bytes: Data = Data([1, 2, 3]), record: String = ArrivalB4Fixture.record,
    version: String = ArrivalB4Fixture.version, author: String = ArrivalB4Fixture.device,
    parents: [String] = [], at: Int64 = 100) throws -> BackendArrivalW3Keys.Value {
    let file = try PortablePath(anchor: .home,
      segments: ["Library", "MobileDevice", "Provisioning Profiles", record + ".mobileprovision"])
    let sealed = try store.seal(bytes)
    return .provisioning(.init(key: .init(identity: .init(recordId: record, versionId: version,
      parents: parents, originDeviceId: author, modifiedAt: at), location: .init(file: file, category: .profile),
      sealed: sealed, keyEpoch: 1)))
  }
  func entry(_ value: BackendArrivalW3Keys.Value) throws -> ArrivalEntry {
    let materials = try value.materials.map { try BackendArrivalW3Keys.Material(sealed: $0, bytes: store.open($0)) }
    let package = BackendArrivalW3Keys.Package(value: value, materials: materials)
    return try BackendArrivalW3Keys.Session.entry(package, body: CloudWire.canonical(package))
  }
  func body(_ value: BackendArrivalW3Keys.Value) throws -> Data {
    let materials = try value.materials.map { try BackendArrivalW3Keys.Material(sealed: $0, bytes: store.open($0)) }
    return try CloudWire.canonical(BackendArrivalW3Keys.Package(value: value, materials: materials))
  }
  func actor(group: String = ArrivalG41Fixture.group) -> CloudDeleteActor {
    .init(by: .person, mac: ArrivalB4Fixture.device, macName: "Local work Mac", at: Self.now - 1000, group: group)
  }
  func managed(_ value: BackendArrivalW3Keys.Value) throws -> String {
    try base.paths.project(BackendArrivalB4SigningCustody.arrivalManagedPath(value))
  }
  func place(_ value: BackendArrivalW3Keys.Value) async throws {
    try await custody.retain(value)
    let bytes = try store.open(try #require(value.materials.first))
    let destination = try managed(value)
    let disk = try BackendArrivalB4SigningDisk(paths: base.paths)
    _ = try await custody.commitPlacement(value) { try disk.commit(bytes, to: destination, expected: value.materials[0]) }
  }
  func remove(_ value: BackendArrivalW3Keys.Value, scope: CloudDeleteScope,
    group: String = ArrivalG41Fixture.group) async throws -> BackendArrivalW8Delete.PendingPublication {
    let entry = try entry(value)
    let item = try #require(try await custody.arrivalW8Item(entry))
    _ = try await custody.arrivalW8Perform(.delete([item], [entry], scope, actor(group: group)), lease: lease)
    return try #require(try await pending(custody).first { $0.intent.group == group })
  }
  func pending(_ owner: BackendArrivalB4SigningCustody) async throws -> [BackendArrivalW8Delete.PendingPublication] {
    guard case .pending(let pending) = try await owner.arrivalW8Perform(.pending, lease: lease) else {
      throw BackendArrivalW8Delete.Failure.unexpectedAnswer
    }
    return pending
  }
  static func withSlices(_ entry: ArrivalEntry, _ slices: [ArrivalSlice]) -> ArrivalEntry {
    .init(kind: entry.kind, recordId: entry.recordId, projectId: entry.projectId, rootId: entry.rootId,
      versionId: entry.versionId, parents: entry.parents, originDeviceId: entry.originDeviceId,
      modifiedAt: entry.modifiedAt, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch,
      platforms: entry.platforms, path: entry.path, payloadType: entry.payloadType, payload: entry.payload,
      rawBytes: entry.rawBytes, rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256,
      slices: slices, removed: entry.removed)
  }

  final class Store: @unchecked Sendable {
    private let root: URL
    private let key = SymmetricKey(size: .bits256)
    private let lock = NSLock()
    private var writes = 0
    private var reads = 0
    private var failed = false
    private var on = true
    private var before: @Sendable () -> Void = {}
    private var labels: [String: String] = [:]
    init(root: URL) throws {
      self.root = root
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    var pointerWrites: Int { lock.withLock { writes } }
    var pointerReads: Int { lock.withLock { reads } }
    var enabled: Bool { get { lock.withLock { on } } set { lock.withLock { on = newValue } } }
    func beforeWriter(_ action: @escaping @Sendable () -> Void) { lock.withLock { before = action } }
    func beforeWrite() {
      let action = lock.withLock { before }
      action()
    }
    func failNextWrite() { lock.withLock { failed = true } }
    func label(_ value: BackendArrivalW3Keys.Value) -> String? {
      lock.withLock { labels[value.identity.recordId + ":" + value.identity.versionId] }
    }
    func setLabel(_ label: String, for value: BackendArrivalW3Keys.Value) {
      lock.withLock { labels[value.identity.recordId + ":" + value.identity.versionId] = label }
    }
    func pointer() throws -> Data? {
      lock.withLock { reads += 1 }
      let file = root.appendingPathComponent("pointer")
      if !FileManager.default.fileExists(atPath: file.path) { return nil }
      return try Data(contentsOf: file)
    }
    func writePointer(_ bytes: Data) throws {
      try lock.withLock {
        if failed { failed = false; throw BackendNativeSigningOwner.Failure.io }
        try durable(bytes, to: root.appendingPathComponent("pointer"))
        writes += 1
      }
    }
    private func durable(_ bytes: Data, to url: URL) throws {
      try bytes.write(to: url, options: .atomic)
      let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { throw BackendNativeSigningOwner.Failure.io }
      defer { Darwin.close(fd) }
      guard fchmod(fd, 0o600) == 0, fsync(fd) == 0 else { throw BackendNativeSigningOwner.Failure.io }
      let directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard directory >= 0 else { throw BackendNativeSigningOwner.Failure.io }
      defer { Darwin.close(directory) }
      guard fsync(directory) == 0 else { throw BackendNativeSigningOwner.Failure.io }
    }
    func seal(_ bytes: Data) throws -> BackendArrivalKeys.Sealed {
      let id = UUID().uuidString.lowercased()
      let encrypted = try AES.GCM.seal(bytes, using: key)
      guard let combined = encrypted.combined else { throw BackendNativeSigningOwner.Failure.verification }
      try durable(combined, to: root.appendingPathComponent(id))
      return .init(reference: id, rawBytes: Int64(bytes.count), rawSha256: CloudSyncBytes.hash(bytes))
    }
    func open(_ material: BackendArrivalKeys.Sealed) throws -> Data {
      guard UUID(uuidString: material.reference) != nil else { throw BackendNativeSigningOwner.Failure.invalidReference }
      let sealed = try AES.GCM.SealedBox(combined: Data(contentsOf: root.appendingPathComponent(material.reference)))
      let bytes = try AES.GCM.open(sealed, using: key)
      guard Int64(bytes.count) == material.rawBytes, CloudSyncBytes.hash(bytes) == material.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      return bytes
    }
    func range(_ material: BackendArrivalKeys.Sealed, offset: Int64, maximum: Int) throws -> Data {
      let bytes = try open(material)
      guard offset >= 0, offset <= material.rawBytes, maximum >= 0 else { throw ArrivalFailure.invalidLayout }
      return bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + maximum))
    }
  }

  struct Auth: CloudAuthenticationPort {
    func credentials() -> CloudAuthSession {
      .init(accessToken: "synthetic-g41-token", refreshToken: "synthetic-g41-refresh", expiresAt: ArrivalG41Fixture.now + 60_000,
        user: .init(id: ArrivalG41Fixture.subject, displayName: "Synthetic"), capabilities: .init(features: []))
    }
    func deviceRegistration() -> CloudDeviceRegistration {
      .init(deviceId: ArrivalB4Fixture.device, label: "Synthetic Mac", platform: .macos, appVersion: "synthetic",
        signPublicJwk: .init(kty: "EC", crv: "P-256", x: "synthetic", y: "synthetic"),
        wrapPublicJwk: .init(kty: "EC", crv: "P-256", x: "synthetic", y: "synthetic"))
    }
    func signRequest(method: String, pathAndQuery: String, body: Data, timestamp: Int64, requestId: String) -> CloudRequestProof {
      .init(deviceId: ArrivalB4Fixture.device, time: timestamp, requestId: requestId, signature: "synthetic-g41-proof")
    }
  }
  actor GateHTTP: ArrivalHTTPPort {
    let mode: Int
    var paths: [String] = []
    var ownerConstructions = 0
    init(mode: Int) { self.mode = mode }
    func noteConstruction() { ownerConstructions += 1 }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> ArrivalHTTPResponse {
      paths.append(request.url?.path ?? "")
      guard request.httpMethod == "GET", request.url?.path == "/v1/arrival/capabilities" else { throw ArrivalFailure.unavailable }
      if mode == 1 { return .init(status: 404, body: Data()) }
      let requestId = try #require(request.value(forHTTPHeaderField: "X-TD-Request"))
      let answer = ArrivalCapabilities(requestId: requestId, protocolName: CloudArrivalWire.protocolName,
        enabled: true, storageEntitled: false, formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
        maxPartBytes: try .init(Int64(CloudArrivalWire.maximumPartBytes)), maxParts: CloudArrivalWire.maximumParts,
        transfersPerDevice: 1, transfersPerAccount: 1, openUploadsPerDevice: 1,
        controlBodyBytes: CloudArrivalWire.maximumControlBytes, storageLimitBytes: .zero, storedBytes: .zero, reservedBytes: .zero,
        unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
      return try .init(status: 200, body: CloudArrivalWire.encode(answer))
    }
  }
  private actor Parts: ArrivalReceivePartPort, ArrivalReceiveTrustPort {
    var descriptors: [String: ArrivalDescriptorAnswer] = [:]
    var parts: [String: Data] = [:]
    func save(_ descriptor: ArrivalDescriptor, key: CloudPublicJWK) throws {
      descriptors[descriptor.bundleId] = try .init(requestId: UUID().uuidString.lowercased(),
        descriptorHash: CloudArrivalWire.descriptorHash(descriptor), descriptor: descriptor, authorSignPublicJwk: key)
    }
    func save(bundle: String, number: Int, bytes: Data) { parts[bundle + ":" + String(number)] = bytes }
    func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
      guard let value = descriptors[bundleId] else { throw ArrivalFailure.unavailable }
      return value
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data {
      guard let value = parts[descriptor.bundleId + ":" + String(partNumber)] else { throw ArrivalFailure.unavailable }
      return value
    }
    func authorKey(deviceId: String) throws -> CloudPublicJWK { throw ArrivalFailure.invalidSignature }
  }
  struct Unlock: ArrivalUnlockPort {
    let key: Data
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
      guard storageClass == .secrets, keyEpoch == 1 else { throw ArrivalFailure.unavailable }
      return key
    }
  }
  private struct NoPlacement: ArrivalPlacementPort {
    func stage(entry: ArrivalEntry) throws { throw ArrivalFailure.unavailable }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) throws { throw ArrivalFailure.unavailable }
    func verifyAndCommit(entry: ArrivalEntry) throws -> ArrivalPlacementReceipt { throw ArrivalFailure.unavailable }
    func abandon(entry: ArrivalEntry) {}
  }

  actor Service {
    private let store: Store
    private let signer = P256.Signing.PrivateKey()
    private let root = Data(repeating: 41, count: 32)
    private let parts = Parts()
    private var indexes: [Int64: ArrivalVerifiedIndex] = [:]
    private var receipts: [String: ArrivalIndexPublished] = [:]
    private var bodies: [String: Data] = [:]
    private var payloadMembers: [String: ArrivalIndexMember] = [:]
    private var failAck = false
    private var failRegister = false
    private var ackHook: @Sendable () -> Void = {}
    private var remoteName: String? = "Remote work Mac"
    var nameReads = 0
    var historyReads = 0
    var acknowledgements: [String] = []
    var recovered: [ArrivalEntry] = []
    var registered: [ArrivalEntry] = []
    var released: Set<String> = []
    init(store: Store) { self.store = store }
    func setRemoteName(_ name: String?) { remoteName = name }
    func authorName(_ id: String) -> String? {
      nameReads += 1
      if id == ArrivalB4Fixture.device { return "Local work Mac" }
      return id == ArrivalG41Fixture.remote ? remoteName : nil
    }
    func failAcknowledgement(_ value: Bool) { failAck = value }
    func failRegistration(_ value: Bool) { failRegister = value }
    func afterAck(_ hook: @escaping @Sendable () -> Void) { ackHook = hook }
    func accepted(_ id: String) -> ArrivalIndexPublished? { receipts[id] }
    func acknowledge(_ id: String, owner: String) throws {
      guard !failAck else { throw ArrivalFailure.unavailable }
      guard receipts[id] != nil, owner == BackendArrivalB4SigningCustody.arrivalOwnerId else { throw ArrivalFailure.identityMismatch }
      acknowledgements.append(id + ":" + owner)
      ackHook()
    }
    func release(_ references: Set<String>) { released.formUnion(references) }
    func retainedParent(_ removal: ArrivalEntry) throws -> (ArrivalEntry, ArrivalVerifiedIndex) {
      historyReads += 1
      for index in indexes.values.sorted(by: { $0.generation > $1.generation }) {
        if let original = index.entries.first(where: { $0.removed == nil && $0.recordId == removal.recordId && removal.parents.contains($0.versionId) }) {
          return (original, index)
        }
      }
      throw ArrivalFailure.unavailable
    }
    func historical(_ entry: ArrivalEntry) throws -> ArrivalVerifiedIndex {
      historyReads += 1
      guard let index = indexes.values.filter({ $0.entries.contains(entry) }).min(by: { $0.generation < $1.generation }) else { throw ArrivalFailure.unavailable }
      return index
    }
    func verified(_ receipt: ArrivalIndexPublished) throws -> ArrivalVerifiedIndex {
      guard receipts[receipt.requestId] == receipt, let index = indexes[receipt.generation.value] else { throw ArrivalFailure.identityMismatch }
      return index
    }
    func recover(_ entry: ArrivalEntry, index: ArrivalVerifiedIndex) throws -> ArrivalPinnedRangeStage.Original {
      guard index.isForAccount(ArrivalG41Fixture.subject), index.entries.contains(entry) else { throw ArrivalFailure.identityMismatch }
      recovered.append(entry)
      return .init(sourceId: BackendArrivalB4SigningCustody.arrivalOwnerId, originalId: entry.versionId,
        rawBytes: entry.rawBytes.value, rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
    }
    func retain(_ entry: ArrivalEntry, read: @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original {
      var bytes = Data()
      while Int64(bytes.count) < entry.rawBytes.value {
        let part = try await read(Int64(bytes.count), 17)
        guard !part.isEmpty else { throw ArrivalFailure.checksumMismatch }
        bytes.append(part)
      }
      guard Int64(bytes.count) == entry.rawBytes.value, CloudSyncBytes.hash(bytes) == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      bodies[entry.versionId] = bytes
      return .init(sourceId: BackendArrivalB4SigningCustody.arrivalOwnerId, originalId: entry.versionId,
        rawBytes: entry.rawBytes.value, rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
    }
    func register(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) throws {
      guard !failRegister else { throw ArrivalFailure.unavailable }
      guard original.originalId == entry.versionId, let bytes = bodies[entry.versionId], CloudSyncBytes.hash(bytes) == entry.rawSha256 else {
        throw ArrivalFailure.checksumMismatch
      }
      registered.append(entry)
    }
    func publish(_ pending: BackendArrivalW8Delete.PendingPublication) async throws -> ArrivalIndexPublished {
      let number = (indexes.keys.max() ?? 0) + 1
      let index = try await catalog(pending.entries, generation: number, intent: pending.intent)
      let answer = try #require(index.publication)
      let receipt = ArrivalIndexPublished(requestId: answer.requestId, generation: index.generation,
        parentGeneration: try .init(number - 1), descriptorHash: answer.descriptorHash,
        inventory: answer.inventory, sequence: try .init(number), committedAt: ArrivalG41Fixture.now)
      receipts[receipt.requestId] = receipt
      return receipt
    }
    func packed(_ entry: ArrivalEntry, body: Data) async throws -> ArrivalEntry {
      guard Int64(body.count) == entry.rawBytes.value, CloudSyncBytes.hash(body) == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      let key = signer
      let manifest = ArrivalManifestSlice(entryId: entry.recordId, versionId: entry.versionId, fileOffset: .zero,
        partOffset: .zero, length: entry.rawBytes, sha256: entry.rawSha256)
      let bundle = try await CloudArrivalBundle(context: .init(subject: ArrivalG41Fixture.subject,
        projectId: entry.projectId, kind: entry.kind, storageClass: .secrets, keyEpoch: entry.keyEpoch,
        createdBy: ArrivalB4Fixture.device, createdAt: 1)).seal(manifest: [manifest], rootKey: root,
        signer: { CloudSecretsCrypto.encode(try key.signature(for: $0).rawRepresentation) },
        read: { offset, maximum in body.subdata(in: Int(offset)..<min(body.count, Int(offset) + maximum)) })
      let descriptor = bundle.descriptor
      try await parts.save(descriptor, key: CloudSecretsCrypto.publicJWK(signer.publicKey.x963Representation))
      await parts.save(bundle: descriptor.bundleId, number: 1, bytes: bundle.ciphertext)
      payloadMembers[descriptor.bundleId] = try .init(bundleId: descriptor.bundleId, descriptorHash: CloudArrivalWire.descriptorHash(descriptor))
      let slice = ArrivalSlice(bundleId: descriptor.bundleId, partNumber: 1, offset: .zero,
        length: entry.rawBytes, sha256: entry.rawSha256)
      return ArrivalG41Fixture.withSlices(entry, [slice])
    }
    func catalog(_ entries: [ArrivalEntry], generation: Int64 = 1, complete: Bool = true,
      subject: String = ArrivalG41Fixture.subject, intent: ArrivalDeleteIntent? = nil) async throws -> ArrivalVerifiedIndex {
      let inventory = try CloudArrivalAccountCatalog.inventory(entries, expectedKinds: ["keys"], complete: complete)
      let number = try ArrivalCounter(generation)
      let parent = try ArrivalCounter(generation - 1)
      let header = ArrivalIndexHeader(projectId: nil, generation: number, parentGenerations: [parent], scanComplete: complete,
        kindRoots: .init(.object([])), counts: .init(.object([])), bytes: inventory.bytes)
      var data = try CloudArrivalWire.encode(header) + Data([10])
      for entry in CloudArrivalAccountCatalog.ordered(entries) { data += try CloudArrivalWire.encode(entry) + Data([10]) }
      let body = data
      let key = signer
      let context = ArrivalBundleContext(subject: subject, projectId: nil, kind: "catalog", storageClass: .secrets,
        keyEpoch: 1, createdBy: ArrivalB4Fixture.device, createdAt: 1, format: CloudArrivalWire.indexFormat)
      let descriptor = try await CloudArrivalBundle(context: context).sealIndex(rootKey: root,
        signer: { CloudSecretsCrypto.encode(try key.signature(for: $0).rawRepresentation) },
        read: { offset, maximum in
          guard offset <= body.count else { throw ArrivalFailure.invalidLayout }
          return body.subdata(in: Int(offset)..<min(body.count, Int(offset) + maximum))
        }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine,
        emit: { part, bytes in await self.parts.save(bundle: context.bundleId, number: part.n, bytes: bytes) })
      let jwk = try CloudSecretsCrypto.publicJWK(signer.publicKey.x963Representation)
      try await parts.save(descriptor, key: jwk)
      let hash = try CloudArrivalWire.descriptorHash(descriptor)
      let members = try Set(entries.flatMap(\.slices).map(\.bundleId)).sorted().map { id -> ArrivalIndexMember in
        guard let member = payloadMembers[id] else { throw ArrivalFailure.unavailable }
        return member
      }
      let requestId = UUID().uuidString.lowercased()
      let draft = ArrivalPublishIndexRequest(requestId: requestId, scope: "account", projectId: nil,
        parentGeneration: parent, descriptorHash: hash, indexBundleIds: [descriptor.bundleId], inventory: inventory,
        signature: "", members: members, deleteIntent: intent)
      let signature = CloudSecretsCrypto.encode(try signer.signature(for: CloudArrivalWire.indexSignatureMessage(subject: subject, request: draft)).rawRepresentation)
      let answer = ArrivalIndexAnswer(requestId: requestId, generation: number, descriptorHash: hash,
        indexBundleIds: [descriptor.bundleId], inventory: inventory, createdBy: ArrivalB4Fixture.device,
        signature: signature, members: members, deleteIntent: intent, publisherSignPublicJwk: jwk, committedAt: ArrivalG41Fixture.now)
      let receiver = CloudArrivalReceiver(subject: subject, parts: parts, trust: parts, unlock: Unlock(key: root), placement: NoPlacement())
      let verified = try await receiver.readAccountCatalog(answer)
      indexes[generation] = verified
      return verified
    }
  }
}
