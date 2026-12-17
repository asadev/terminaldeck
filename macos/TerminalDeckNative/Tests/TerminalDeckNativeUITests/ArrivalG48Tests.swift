import Darwin
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Scratch retained owners only. G02/G61 are supplied by their declared owners at join.
/// Written in this lane; no method or expanded case has been executed here.
@Suite(.serialized, .timeLimit(.minutes(1)))
@MainActor
final class ArrivalG48Tests {
  @Test func cloudStoreUsesRegisteredAuthorityAndRetainsReplacedBytes() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    try await rig.owner.storeWrite("note.txt", bytes: Data("replacement".utf8), modified: 123_000, expecting: rig.oldHash)
    #expect(try Data(contentsOf: rig.file) == Data("replacement".utf8))
    let versions = BackendCloudVersionKeeper(root: rig.versions)
    #expect(versions.content(kind: rig.owner.profile.keeperKind, sha256: rig.oldHash) == Rig.old)
    #expect(try versions.versions(itemKey: rig.owner.profile.keeperKind + ":note.txt").contains { $0.sha256 == rig.oldHash })
    #expect(CloudFolderDisk.modified(rig.folder, "note.txt") == 123_000)
    #expect(rig.checks.withLock { $0 > 0 })
  }

  @Test func ordinarySaveAndG02ReserveUseTheSameExclusion() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    let pause = Pause()
    await rig.owner.setBeforeStoreCommitForTests { await pause.suspend() }
    let save = Task { try await rig.save() }
    await pause.reached()
    #expect(throws: ArrivalReceiveFailure.ownerBusy) { try rig.owner.arrivalExclusion.withExclusive {} }
    await #expect(throws: Error.self) {
      _ = try await rig.files.reserveArrivalOwner(sourceId: Rig.source, entry: nil, lifetime: rig.account)
    }
    await pause.resume()
    try await save.value
    try rig.owner.arrivalExclusion.withExclusive {}
  }

  @Test(arguments: [Revocation.account, .generation, .attachment, .root, .grant])
  func suspensionBeforeSaveRechecksEveryAuthority(revoke: Revocation) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    let pause = Pause()
    await rig.owner.setBeforeStoreCommitForTests { await pause.suspend() }
    let save = Task { try await rig.save() }
    await pause.reached()
    rig.revoke(revoke)
    await pause.resume()
    await #expect(throws: Error.self) { try await save.value }
    #expect(try Data(contentsOf: rig.file) == Rig.old)
    try rig.owner.arrivalExclusion.withExclusive {}
    let released = try rig.locks.reserve([rig.folder], arrival: false)
    withExtendedLifetime(released) {}
  }

  @Test(arguments: [CloudLocalMark.notOnThisMac, .onlyOnThisMac])
  func aNewMarkDuringSuspensionPreventsOrdinarySave(mark: CloudLocalMark) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    // The mark is the actual owner's durable table. This simulates another policy owner
    // changing it while the asynchronous writer holds its acquired root reservation.
    _ = try await rig.owner.arrivalFileCustody()
    let pause = Pause()
    await rig.owner.setBeforeStoreCommitForTests { await pause.suspend() }
    let save = Task { try await rig.save() }
    await pause.reached()
    try await rig.owner.setG48MarkForTests(path: "note.txt", mark: mark)
    await pause.resume()
    await #expect(throws: Error.self) { try await save.value }
    #expect(try Data(contentsOf: rig.file) == Rig.old)
    #expect(try await rig.owner.localMark(path: "note.txt") == mark)
  }

  @Test func taskCancellationReleasesTheExactReservation() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    let pause = Pause()
    await rig.owner.setBeforeStoreCommitForTests { await pause.suspend() }
    let save = Task { try await rig.save() }
    await pause.reached()
    save.cancel()
    await pause.resume()
    await #expect(throws: CancellationError.self) { try await save.value }
    #expect(try Data(contentsOf: rig.file) == Rig.old)
    try rig.owner.arrivalExclusion.withExclusive {}
  }

  @Test func unbindRevokesAnAlreadySuspendedOrdinaryWriter() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    let pause = Pause()
    await rig.owner.setBeforeStoreCommitForTests { await pause.suspend() }
    let save = Task { try await rig.save() }
    await pause.reached()
    await rig.owner.arrivalUnbindFiles(rig.id)
    await pause.resume()
    await #expect(throws: CancellationError.self) { try await save.value }
    #expect(try Data(contentsOf: rig.file) == Rig.old)
  }

  @Test func anOldStopDoesNotUnbindTheNewCut() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    await rig.owner.arrivalUnbindFiles(UUID())
    try await rig.save()
    #expect(try Data(contentsOf: rig.file) == Rig.new)
  }

  @Test func changedProjectRootCannotReceiveBytesCapturedAtTheOldRoot() async throws {
    let rig = try Rig(manyRoots: true)
    defer { rig.remove() }
    try await rig.bind()
    let pause = Pause()
    await rig.owner.setBeforeStoreCommitForTests { await pause.suspend() }
    let save = Task { try await rig.save() }
    await pause.reached()
    let other = rig.temp.appendingPathComponent("other")
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    await rig.owner.setRoots(["project": other])
    await pause.resume()
    await #expect(throws: Error.self) { try await save.value }
    #expect(try Data(contentsOf: rig.file) == Rig.old)
    #expect(!FileManager.default.fileExists(atPath: other.appendingPathComponent("note.txt").path))
  }

  @Test func wrongExpectedOriginalDoesNotWriteOrRetainAnInventedVersion() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    await #expect(throws: CloudFailure.versionChanged) {
      try await rig.owner.storeWrite("note.txt", bytes: Rig.new, modified: nil, expecting: String(repeating: "0", count: 64))
    }
    #expect(try Data(contentsOf: rig.file) == Rig.old)
    #expect(try BackendCloudVersionKeeper(root: rig.versions).versions(itemKey: "cloudFolder:note.txt").isEmpty)
  }

  @Test func failedKeeperCannotReplaceLiveBytes() async throws {
    let rig = try Rig(brokenKeeper: true)
    defer { rig.remove() }
    try await rig.bind()
    await #expect(throws: Error.self) { try await rig.save() }
    #expect(try Data(contentsOf: rig.file) == Rig.old)
  }

  @Test func failedWriteLeavesTheRetainedOriginalAvailable() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    // A hard link is outside the ordinary writer's single-name file contract. The real
    // keeper retains the old content before descriptor-relative placement refuses it.
    let alias = rig.temp.appendingPathComponent("alias")
    try FileManager.default.linkItem(at: rig.file, to: alias)
    await #expect(throws: Error.self) { try await rig.save() }
    #expect(try Data(contentsOf: alias) == Rig.old)
    #expect(try Data(contentsOf: rig.file) == Rig.old)
    #expect(BackendCloudVersionKeeper(root: rig.versions).content(kind: "cloudFolder", sha256: rig.oldHash) == Rig.old)
  }

  @Test func activeOrdinarySaveExcludesAnActualSessionRootLease() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    let session = try rig.locks.reserve([rig.folder], arrival: false)
    await #expect(throws: Error.self) { try await rig.save() }
    #expect(try Data(contentsOf: rig.file) == Rig.old)
    withExtendedLifetime(session) {}
  }

  @Test func cloudAddConsumesTheSameRegisteredRootAuthority() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    let incoming = rig.temp.appendingPathComponent("incoming.txt")
    try Data("new import".utf8).write(to: incoming)
    rig.policy.withLock { $0.rootCurrent = false }
    await #expect(throws: Error.self) { try await rig.owner.add(incoming) }
    #expect(!FileManager.default.fileExists(atPath: rig.folder.appendingPathComponent("incoming.txt").path))
  }

  @Test func authorityRegistrationRejectsAnotherOwnersExclusion() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let wrong = BackendArrivalB1FileAuthority.Binding(roots: [rig.folder], exclusion: .init(), account: rig.account, check: {})
    await #expect(throws: ArrivalFailure.identityMismatch) {
      try await rig.owner.arrivalBindFiles(rig.access(), files: rig.files, sources: [Rig.source: wrong])
    }
    #expect(!FileManager.default.fileExists(atPath: rig.locks.directory.path))
  }

  @Test func registrationRejectsWrongAccountAndUnownedRoot() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let foreign = BackendArrivalB1FileAuthority.Binding(roots: [rig.folder], exclusion: rig.owner.arrivalExclusion,
      account: .init(), check: {})
    await #expect(throws: ArrivalFailure.identityMismatch) {
      try await rig.owner.arrivalBindFiles(rig.access(), files: rig.files, sources: [Rig.source: foreign])
    }
    let outside = BackendArrivalB1FileAuthority.Binding(roots: [rig.temp], exclusion: rig.owner.arrivalExclusion,
      account: rig.account, check: {})
    await #expect(throws: ArrivalReceiveFailure.unsafePath) {
      try await rig.owner.arrivalBindFiles(rig.access(), files: rig.files, sources: [Rig.source: outside])
    }
  }

  @Test func sourceSelectionRefusesAnAmbiguousRegisteredIdentity() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let source = rig.binding()
    let cut = BackendCloudOrdinaryFileBinding(access: rig.access(), files: rig.files, sources: ["first": source, "second": source])
    #expect(throws: ArrivalFailure.unavailable) { _ = try cut.source(for: rig.file) }
    #expect(throws: ArrivalFailure.unavailable) { _ = try cut.source(for: rig.temp.appendingPathComponent("unowned")) }
  }

  @Test func noHandoverConstructsNoRegistryLocksOrKeeper() throws {
    let temp = Bundle(for: ArrivalG48Tests.self).bundleURL.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent("arrival-g48-inert-" + UUID().uuidString)
    let owner = try BackendCloudFolder(deviceId: Rig.device, folder: temp.appendingPathComponent("files"),
      stateRoot: temp.appendingPathComponent("state"), everyMacUnderstands: { false },
      arrivalLocks: .init(directory: temp.appendingPathComponent("locks")))
    withExtendedLifetime(owner) {}
    #expect(!FileManager.default.fileExists(atPath: temp.path))
  }

  @Test func legacyAccessOnlyBindingKeepsOrdinaryWriterCompatibility() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.owner.arrivalBindFiles(rig.access())
    try await rig.save()
    #expect(try Data(contentsOf: rig.file) == Rig.new)
    await #expect(throws: Error.self) {
      _ = try await rig.files.reserveArrivalOwner(sourceId: Rig.source, entry: nil, lifetime: rig.account)
    }
  }

  @Test func offFactoryRefusesBeforeAnyOwnerIO() async throws {
    try await assertInertFactory(enabled: false, entitled: true, hasOwners: true)
  }

  @Test func freeFactoryRefusesBeforeAnyOwnerIO() async throws {
    try await assertInertFactory(enabled: true, entitled: false, hasOwners: true)
  }

  @Test func absentNativeOwnerRefusesInsteadOfCompleteZero() async throws {
    try await assertInertFactory(enabled: true, entitled: true, hasOwners: false)
  }

  @Test func bootOrdinaryCaptureUsesTheRealBootExclusion() async throws {
    let rig = try BootRig()
    defer { rig.remove() }
    try await rig.prepareAndBind()
    try Rig.new.write(to: rig.place.root.appendingPathComponent("CLAUDE.md"))
    let reservation = try await rig.files.reserveArrivalOwner(sourceId: BootRig.source, entry: nil, lifetime: rig.account)
    #expect(throws: ArrivalReceiveFailure.ownerBusy) { try rig.boot.arrivalExclusion.withExclusive {} }
    await reservation.release()
    try await rig.boot.refresh()
    let mirror = await rig.boot.copy(rig.place.sourceId)
    #expect(try Data(contentsOf: mirror.appendingPathComponent("CLAUDE.md")) == Rig.new)
  }

  @Test func bootFinalCommitRechecksAccountAndProfileRoot() async throws {
    let rig = try BootRig()
    defer { rig.remove() }
    try await rig.prepareAndBind()
    rig.current.withLock { $0 = false }
    try Rig.new.write(to: rig.place.root.appendingPathComponent("CLAUDE.md"))
    await #expect(throws: Error.self) { try await rig.boot.refresh() }
    let mirror = await rig.boot.copy(rig.place.sourceId)
    #expect(try Data(contentsOf: mirror.appendingPathComponent("CLAUDE.md")) == Rig.old)
  }

  @Test func bootAttachmentCancellationCannotWriteItsMirror() async throws {
    let rig = try BootRig()
    defer { rig.remove() }
    try await rig.prepareAndBind()
    rig.attachment.invalidate()
    try Rig.new.write(to: rig.place.root.appendingPathComponent("CLAUDE.md"))
    await #expect(throws: CancellationError.self) { try await rig.boot.refresh() }
    let mirror = await rig.boot.copy(rig.place.sourceId)
    #expect(try Data(contentsOf: mirror.appendingPathComponent("CLAUDE.md")) == Rig.old)
  }

  @Test func artifactStoreCreationAndFeedUseItsRetainedFolderOwner() async throws {
    let rig = try ArtifactRig()
    defer { rig.remove() }
    try await rig.prepareAndBind()
    let copied = try await rig.artifacts.feed([rig.entry])
    #expect(copied == 1)
    #expect(try Data(contentsOf: rig.store.appendingPathComponent("project/report.md")) == Rig.old)
    let items = try await rig.artifacts.items()
    #expect(items.count == 1)
    #expect(items.first?.madeBy == "Synthetic agent")
    #expect(try await rig.artifacts.owner.arrivalFileCustody().currentEntries().isEmpty)
  }

  @Test func failedArtifactFeedIsNotAcknowledgedAsFed() async throws {
    let rig = try ArtifactRig()
    defer { rig.remove() }
    try await rig.prepareAndBind()
    rig.attachment.invalidate()
    await #expect(throws: CancellationError.self) { try await rig.artifacts.feed([rig.entry]) }
    #expect(!FileManager.default.fileExists(atPath: rig.store.appendingPathComponent("project/report.md").path))
    #expect(try await rig.artifacts.g48FedStateForTests("project/report.md") == nil)
  }

  @Test func artifactAboutFailureRetriesBeforeFeedAcknowledgement() async throws {
    let rig = try ArtifactRig()
    defer { rig.remove() }
    try await rig.prepareAndBind()
    let pause = Pause()
    let calls = Mutex(0)
    await rig.artifacts.owner.setBeforeStoreCommitForTests {
      let call = calls.withLock { value in value += 1; return value }
      if call == 2 { await pause.suspend() }
    }
    let feed = Task { try await rig.artifacts.feed([rig.entry]) }
    await pause.reached()
    rig.current.withLock { $0 = false }
    await pause.resume()
    #expect(try await feed.value == 0)
    #expect(try await rig.artifacts.g48FedStateForTests("project/report.md") == nil)
    rig.current.withLock { $0 = true }
    await rig.artifacts.owner.setBeforeStoreCommitForTests(nil)
    _ = try await rig.artifacts.feed([rig.entry])
    #expect(try await rig.artifacts.g48FedStateForTests("project/report.md") == "fed")
    #expect(try await rig.artifacts.items().first?.madeBy == "Synthetic agent")
  }

  @Test func emptyArtifactInventoryIsDifferentFromMissingStore() async throws {
    let rig = try ArtifactRig()
    defer { rig.remove() }
    try await rig.artifacts.prepareStore()
    #expect(try await rig.artifacts.items().isEmpty)
    try FileManager.default.removeItem(at: rig.store)
    await #expect(throws: ArrivalFailure.unavailable) { try await rig.artifacts.items() }
  }

  @Test func unreadableArtifactShapeDoesNotBecomeCompleteZero() async throws {
    let rig = try ArtifactRig()
    defer { rig.remove() }
    try Data("not a store directory".utf8).write(to: rig.store)
    await #expect(throws: ArrivalFailure.unavailable) { try await rig.artifacts.items() }
  }

  @Test(arguments: ["../outside", "/absolute", "sub//name", "sub/../name"])
  func descriptorWriterRejectsUnsafeRelativePaths(relative: String) throws {
    let rig = try Rig()
    defer { rig.remove() }
    #expect(throws: Error.self) {
      try BackendCloudOrdinaryFileDisk.write(root: rig.folder, relative: relative, bytes: Rig.new, expecting: nil, modified: nil)
    }
    #expect(try Data(contentsOf: rig.file) == Rig.old)
  }

  @Test func descriptorWriterDoesNotFollowAnIntermediateSymlink() throws {
    let rig = try Rig()
    defer { rig.remove() }
    let outside = rig.temp.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: rig.folder.appendingPathComponent("linked"), withDestinationURL: outside)
    #expect(throws: Error.self) {
      try BackendCloudOrdinaryFileDisk.write(root: rig.folder, relative: "linked/escaped.txt", bytes: Rig.new, expecting: nil, modified: nil)
    }
    #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("escaped.txt").path))
  }

  @Test func descriptorWriterChecksReadbackAndPreservesMode() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: rig.file.path)
    try BackendCloudOrdinaryFileDisk.write(root: rig.folder, relative: "note.txt", bytes: Rig.new, expecting: rig.oldHash, modified: 200_000)
    let node = try BackendArrivalProjects.Disk.local.node(rig.file)
    #expect(node.mode == 0o750)
    #expect(node.modifiedAt == 200_000)
    #expect(try Data(contentsOf: rig.file) == Rig.new)
    #expect(try FileManager.default.contentsOfDirectory(atPath: rig.folder.path) == ["note.txt"])
  }

  @Test func removedObserverReceivesNoLaterOrdinaryWrite() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    let calls = Mutex(0)
    let token = await rig.owner.arrivalObserve { calls.withLock { $0 += 1 } }
    await rig.owner.arrivalUnobserve(token)
    try await rig.save()
    #expect(calls.withLock { $0 } == 0)
  }

  @Test func successfulOrdinaryWriteNotifiesTheExistingSubscriptionOnce() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    let calls = Mutex(0)
    let token = await rig.owner.arrivalObserve { calls.withLock { $0 += 1 } }
    try await rig.save()
    await rig.owner.arrivalUnobserve(token)
    #expect(calls.withLock { $0 } == 1)
  }

  @Test func catalogHandoffPreservesTheAuthenticOriginal() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    let original = try rig.entry()
    let custody = try await rig.owner.arrivalFileCustody()
    try custody.adopt(original, fingerprint: rig.fingerprint(original), place: "note.txt")
    let answer = try await rig.owner.arrivalW8Perform(.catalog([original]), lease: rig.lease)
    guard case .done = answer else { Issue.record("The actual file keeper did not accept catalog metadata"); return }
    #expect(try custody.manualEntry(original.recordId) == original)
    #expect(try Data(contentsOf: rig.file) == Rig.old)
  }

  @Test func recordPublicationSurvivesReopenBeforeFinalAcknowledgement() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    let pending = try await rig.removeThroughActualKeeper()
    let verified = try await ArrivalB9Fixtures.verified(pending.entries, intent: pending.intent)
    let receipt = try Rig.receipt(verified.answer)
    _ = try await rig.owner.arrivalW8Perform(.recordPublication(pending, receipt), lease: rig.lease)
    let reopened = try rig.reopen()
    try await reopened.arrivalBindFiles(rig.access())
    guard case .pending(let rows) = try await reopened.arrivalW8Perform(.pending, lease: rig.lease) else {
      Issue.record("The retained file transaction did not replay its pending action"); return
    }
    #expect(rows.count == 1)
    #expect(rows.first?.entries == pending.entries)
    #expect(rows.first?.publicationReceipt == receipt)
    #expect(BackendCloudVersionKeeper(root: rig.versions).content(kind: "cloudFolder", sha256: rig.oldHash) == Rig.old)
  }

  @Test func aReceiptAloneCannotAcknowledgeTheRemoval() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    let pending = try await rig.removeThroughActualKeeper()
    let verified = try await ArrivalB9Fixtures.verified(pending.entries, intent: pending.intent)
    let receipt = try Rig.receipt(verified.answer)
    _ = try await rig.owner.arrivalW8Perform(.recordPublication(pending, receipt), lease: rig.lease)
    await #expect(throws: Error.self) { try await rig.owner.arrivalW8Perform(.published(pending, receipt), lease: rig.lease) }
    guard case .pending(let rows) = try await rig.owner.arrivalW8Perform(.pending, lease: rig.lease) else {
      Issue.record("Missing real keeper transaction"); return
    }
    #expect(rows.count == 1)
  }

  @Test func matchingReceiverVerifiedAckClearsOnlyTheAcceptedPendingAction() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    let pending = try await rig.removeThroughActualKeeper()
    let verified = try await ArrivalB9Fixtures.verified(pending.entries, intent: pending.intent)
    let receipt = try Rig.receipt(verified.answer)
    _ = try await rig.owner.arrivalW8Perform(.recordPublication(pending, receipt), lease: rig.lease)
    _ = try await BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(verified.index) {
      try await rig.owner.arrivalW8Perform(.published(pending, receipt), lease: rig.lease)
    }
    guard case .pending(let rows) = try await rig.owner.arrivalW8Perform(.pending, lease: rig.lease) else {
      Issue.record("Missing real keeper transaction"); return
    }
    #expect(rows.isEmpty)
    #expect(BackendCloudVersionKeeper(root: rig.versions).content(kind: "cloudFolder", sha256: rig.oldHash) == Rig.old)
  }

  @Test func mismatchedReceiptCannotReplaceAnAlreadyRecordedAcceptance() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    let pending = try await rig.removeThroughActualKeeper()
    let verified = try await ArrivalB9Fixtures.verified(pending.entries, intent: pending.intent)
    let receipt = try Rig.receipt(verified.answer)
    _ = try await rig.owner.arrivalW8Perform(.recordPublication(pending, receipt), lease: rig.lease)
    let wrong = ArrivalIndexPublished(requestId: receipt.requestId, generation: receipt.generation,
      parentGeneration: receipt.parentGeneration, descriptorHash: String(repeating: "f", count: 64),
      inventory: receipt.inventory, sequence: receipt.sequence, committedAt: receipt.committedAt)
    await #expect(throws: Error.self) { try await rig.owner.arrivalW8Perform(.recordPublication(pending, wrong), lease: rig.lease) }
    guard case .pending(let rows) = try await rig.owner.arrivalW8Perform(.pending, lease: rig.lease) else {
      Issue.record("Missing real keeper transaction"); return
    }
    #expect(rows.first?.publicationReceipt == receipt)
  }

  @Test func foreignW8AccountCannotPersistAReceiptOrReadPending() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    try await rig.bind()
    let foreign = BackendArrivalW8Delete.Lease(account: .init(), attachment: .init())
    await #expect(throws: ArrivalFailure.identityMismatch) { try await rig.owner.arrivalW8Perform(.pending, lease: foreign) }
  }

  @Test func aiBinRefusalPrecedesEveryOwnerAndHistoryPort() async throws {
    let calls = Mutex(0)
    let coordinator = BackendArrivalW8Delete(subject: ArrivalB9Fixtures.subject, deviceId: Rig.device,
      lifetime: .init(), ports: .init(check: { calls.withLock { $0 += 1 } }, syncEnabled: { _ in true },
        mark: { _, _ in throw ArrivalFailure.unavailable }, target: { _ in throw ArrivalFailure.unavailable },
        owners: { calls.withLock { $0 += 1 }; throw ArrivalFailure.unavailable },
        manuals: { calls.withLock { $0 += 1 }; throw ArrivalFailure.unavailable },
        history: { _, _ in calls.withLock { $0 += 1 }; throw ArrivalFailure.unavailable },
        publish: { _, _ in throw ArrivalFailure.unavailable }, sourceChanged: { _ in }, macName: { _ in "Synthetic Mac" }))
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { try await coordinator.contents(allowBin: false) }
    #expect(calls.withLock { $0 } == 0)
    await coordinator.stop()
  }

  enum Revocation: Sendable { case account, generation, attachment, root, grant }

  private func assertInertFactory(enabled: Bool, entitled: Bool, hasOwners: Bool) async throws {
    // Reuse the retained joined fixture; do not construct another native/account owner graph.
    let fixture = try await ArrivalB10CompositionTests.Fixture(enabled: enabled, entitled: entitled, hasOwners: hasOwners)
    do {
      let before = Set(try FileManager.default.subpathsOfDirectory(atPath: fixture.directory.path))
      await #expect(throws: ArrivalFailure.unavailable) { try await NativeArrivalB1Files.make(fixture.context) }
      #expect(Set(try FileManager.default.subpathsOfDirectory(atPath: fixture.directory.path)) == before)
      try await fixture.close()
    } catch {
      try await fixture.close()
      throw error
    }
  }

  private actor Pause {
    private var suspended = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var observers: [CheckedContinuation<Void, Never>] = []
    func suspend() async {
      suspended = true
      for observer in observers { observer.resume() }
      observers.removeAll()
      if !released { await withCheckedContinuation { waiter = $0 } }
    }
    func reached() async { if !suspended { await withCheckedContinuation { observers.append($0) } } }
    func resume() { released = true; waiter?.resume(); waiter = nil }
  }

  private struct Policy { var rootCurrent = true; var grantCurrent = true }

  private final class Rig: @unchecked Sendable {
    static let device = ArrivalB9Fixtures.device
    static let source = "registered-cloud-owner"
    static let old = Data("retained original\n".utf8)
    static let new = Data("ordinary replacement\n".utf8)
    let temp: URL, folder: URL, file: URL, versions: URL, stateRoot: URL
    let owner: BackendCloudFolder
    let locks: BackendArrivalB1FileAuthority.Locks
    let files: BackendArrivalB1FileAuthority
    let account = CloudArrivalWriteLifetime(), generation = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let id = UUID()
    let policy = Mutex(Policy()), checks = Mutex(0)
    let manyRoots: Bool
    var relative: String { manyRoots ? "project/note.txt" : "note.txt" }
    var oldHash: String { CloudSyncBytes.hash(Self.old) }
    var lease: BackendArrivalW8Delete.Lease { .init(account: account, attachment: attachment) }

    init(manyRoots: Bool = false, brokenKeeper: Bool = false) throws {
      temp = Bundle(for: ArrivalG48Tests.self).bundleURL.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent("arrival-g48-" + UUID().uuidString, isDirectory: true)
      folder = temp.appendingPathComponent("files", isDirectory: true)
      file = folder.appendingPathComponent("note.txt")
      versions = temp.appendingPathComponent("versions", isDirectory: true)
      stateRoot = temp.appendingPathComponent("state", isDirectory: true)
      locks = .init(directory: temp.appendingPathComponent("locks", isDirectory: true))
      self.manyRoots = manyRoots
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Self.old.write(to: file)
      try FileManager.default.setAttributes([.posixPermissions: 0o644, .modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: file.path)
      if brokenKeeper { try Data("obstruction".utf8).write(to: versions) }
      owner = try BackendCloudFolder(deviceId: Self.device, folder: folder, stateRoot: stateRoot, versionsRoot: versions,
        roots: manyRoots ? .init(many: ["project": folder]) : nil, everyMacUnderstands: { true }, arrivalLocks: locks)
      files = .init(locks: locks, source: { _ in throw ArrivalFailure.unavailable },
        destination: { _, _ in throw ArrivalFailure.unavailable }, repository: { _, _ in throw ArrivalFailure.unavailable })
    }
    func remove() { try? FileManager.default.removeItem(at: temp) }
    func check() throws {
      checks.withLock { $0 += 1 }
      guard policy.withLock({ $0.rootCurrent && $0.grantCurrent }) else { throw CloudFailure.versionChanged }
    }
    func access() -> BackendArrivalB1FileAuthority.OwnerAccess {
      let root = folder
      return .init(id: id, account: account, generation: generation, attachment: attachment, kinds: ["cloud-folder"],
        check: { [self] in try check() }, target: { _ in .init(root: root, segments: ["note.txt"], mode: 0o644) },
        choice: { [self] _ in policy.withLock { $0.grantCurrent } })
    }
    func binding() -> BackendArrivalB1FileAuthority.Binding {
      .init(roots: [folder], exclusion: owner.arrivalExclusion, account: account, attachment: generation,
        check: { [self] in try check() })
    }
    func bind() async throws { try await owner.arrivalBindFiles(access(), files: files, sources: [Self.source: binding()]) }
    func save() async throws { try await owner.storeWrite(relative, bytes: Self.new, modified: nil, expecting: oldHash) }
    func revoke(_ cause: Revocation) {
      switch cause {
      case .account: account.invalidate()
      case .generation: generation.invalidate()
      case .attachment: attachment.invalidate()
      case .root: policy.withLock { $0.rootCurrent = false }
      case .grant: policy.withLock { $0.grantCurrent = false }
      }
    }
    func reopen() throws -> BackendCloudFolder {
      try .init(deviceId: Self.device, folder: folder, stateRoot: stateRoot, versionsRoot: versions,
        everyMacUnderstands: { true }, arrivalLocks: locks)
    }
    func entry() throws -> ArrivalEntry {
      let path = try PortablePath(anchor: .deck, segments: ["note.txt"])
      let encoded = try NativeRPCValue.parseJSON(CloudWire.canonical(path))
      return try .init(kind: "cloud-folder", recordId: "original-file", projectId: nil, rootId: nil,
        versionId: "48000000-0000-4000-8000-000000000002", parents: [], originDeviceId: Self.device,
        modifiedAt: 10_000, storageClass: .brain, keyEpoch: 1, platforms: [.macos], path: path,
        payloadType: "td-arrival-file-1", payload: CloudValue(.object([.init("file", encoded), .init("type", .string("file")),
          .init("mode", .number(420)), .init("mtime", .number(10_000))])),
        rawBytes: .init(Int64(Self.old.count)), rawSha256: oldHash, slices: [])
    }
    func fingerprint(_ entry: ArrivalEntry) throws -> String {
      CloudSyncBytes.hash(try CloudWire.canonical(entry.payload) + Data(entry.rawSha256.utf8))
    }
    func removeThroughActualKeeper() async throws -> BackendArrivalW8Delete.PendingPublication {
      let entry = try entry(), custody = try await owner.arrivalFileCustody()
      try custody.adopt(entry, fingerprint: fingerprint(entry), place: "note.txt")
      let item = try #require(await owner.arrivalW8Item(entry))
      let actor = CloudDeleteActor(by: .ai, mac: Self.device, macName: "Synthetic Mac", session: "synthetic-session",
        agent: "Synthetic agent", at: 20_000, group: UUID().uuidString.lowercased())
      _ = try await owner.arrivalW8Perform(.delete([item], [entry], .everywhere, actor), lease: lease)
      guard case .pending(let rows) = try await owner.arrivalW8Perform(.pending, lease: lease), let pending = rows.first else {
        throw ArrivalFailure.unavailable
      }
      return pending
    }
    static func receipt(_ answer: ArrivalIndexAnswer) throws -> ArrivalIndexPublished {
      .init(requestId: answer.requestId, generation: answer.generation, parentGeneration: try .init(answer.generation.value - 1),
        descriptorHash: answer.descriptorHash, inventory: answer.inventory, sequence: try .init(8),
        committedAt: try #require(answer.committedAt))
    }
  }

  private final class BootRig: @unchecked Sendable {
    static let source = "registered-rule-owner"
    let temp: URL
    let place: BackendCloudBootFilesPlace
    let boot: BackendCloudBootFiles
    let files: BackendArrivalB1FileAuthority
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let current = Mutex(true)
    init() throws {
      temp = Bundle(for: ArrivalG48Tests.self).bundleURL.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent("arrival-g48-boot-" + UUID().uuidString)
      let root = temp.appendingPathComponent("project")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try Rig.old.write(to: root.appendingPathComponent("CLAUDE.md"))
      place = .init(kind: .project, identity: "registered-project", root: root, chosen: true)
      let locks = BackendArrivalB1FileAuthority.Locks(directory: temp.appendingPathComponent("locks"))
      boot = try .init(deviceId: Rig.device, stateRoot: temp.appendingPathComponent("state"), arrivalLocks: locks)
      files = .init(locks: locks, source: { _ in throw ArrivalFailure.unavailable }, destination: { _, _ in throw ArrivalFailure.unavailable },
        repository: { _, _ in throw ArrivalFailure.unavailable })
    }
    func prepareAndBind() async throws {
      try await boot.setPlaces([place])
      let access = BackendArrivalB1FileAuthority.OwnerAccess(id: UUID(), account: account, generation: .init(), attachment: attachment,
        kinds: ["rules"], check: { [self] in guard current.withLock({ $0 }) else { throw CloudFailure.versionChanged } },
        target: { [place] _ in .init(root: place.root, segments: ["CLAUDE.md"], mode: 0o644) }, choice: { _ in true })
      let binding = BackendArrivalB1FileAuthority.Binding(roots: [place.root], exclusion: boot.arrivalExclusion,
        account: account, attachment: attachment, check: { [self] in guard current.withLock({ $0 }) else { throw CloudFailure.versionChanged } })
      try await boot.arrivalBindFiles(access, files: files, sources: [Self.source: binding])
    }
    func remove() { try? FileManager.default.removeItem(at: temp) }
  }

  private final class ArtifactRig: @unchecked Sendable {
    let temp: URL, store: URL
    let artifacts: BackendCloudArtifacts
    let files: BackendArrivalB1FileAuthority
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let current = Mutex(true)
    let entry: CloudArtifactEntry
    init() throws {
      temp = Bundle(for: ArrivalG48Tests.self).bundleURL.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent("arrival-g48-artifact-" + UUID().uuidString)
      let project = temp.appendingPathComponent("project")
      try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
      try Rig.old.write(to: project.appendingPathComponent("report.md"))
      store = temp.appendingPathComponent("store")
      let locks = BackendArrivalB1FileAuthority.Locks(directory: temp.appendingPathComponent("locks"))
      artifacts = try .init(deviceId: Rig.device, store: store, stateRoot: temp.appendingPathComponent("state"),
        everyMacUnderstands: { true }, arrivalLocks: locks)
      files = .init(locks: locks, source: { _ in throw ArrivalFailure.unavailable }, destination: { _, _ in throw ArrivalFailure.unavailable },
        repository: { _, _ in throw ArrivalFailure.unavailable })
      entry = .init(projectId: "project", projectName: "Synthetic project", root: project.path, relPath: "report.md",
        name: "Report", madeBy: "Synthetic agent", createdAt: 100)
    }
    func prepareAndBind() async throws {
      try await artifacts.prepareStore()
      try await artifacts.owner.markCloudRead()
      let access = BackendArrivalB1FileAuthority.OwnerAccess(id: UUID(), account: account, generation: .init(), attachment: attachment,
        kinds: ["artifacts"], check: { [self] in guard current.withLock({ $0 }) else { throw CloudFailure.versionChanged } },
        target: { [store] _ in .init(root: store, segments: ["project", "report.md"], mode: 0o644) }, choice: { _ in true })
      let binding = BackendArrivalB1FileAuthority.Binding(roots: [store], exclusion: artifacts.owner.arrivalExclusion,
        account: account, attachment: attachment, check: { [self] in guard current.withLock({ $0 }) else { throw CloudFailure.versionChanged } })
      try await artifacts.owner.arrivalBindFiles(access, files: files, sources: ["registered-artifact-owner": binding])
    }
    func remove() { try? FileManager.default.removeItem(at: temp) }
  }
}

// Actor-isolated probes call the actual scratch tables; no production supplier or alternate store.
private extension BackendCloudFolder {
  func setG48MarkForTests(path: String, mark: CloudLocalMark) throws {
    try deleteState().putMark(.init(place: path, mark: mark, at: 30_000))
  }
}
private extension BackendCloudArtifacts {
  func g48FedStateForTests(_ path: String) throws -> String? {
    try database().first("SELECT state FROM artifacts_fed WHERE path=?", [.text(path)])?.string(0)
  }
}
