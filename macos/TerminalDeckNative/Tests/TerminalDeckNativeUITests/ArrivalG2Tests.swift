import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

@Suite(.serialized)
@MainActor
final class ArrivalG2Tests {
  @Test func unknownSourceCannotOpenLocksOrReadAnOwner() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files()
    let calls = Mutex(0)
    #expect(throws: ArrivalFailure.unavailable) {
      try files.withCapture(sourceId: "unknown") { calls.withLock { $0 += 1 } }
    }
    await #expect(throws: ArrivalFailure.unavailable) {
      _ = try await files.reserveArrivalOwner(sourceId: "unknown", entry: nil, lifetime: rig.account)
    }
    #expect(calls.withLock { $0 } == 0)
    #expect(!FileManager.default.fileExists(atPath: rig.locks.directory.path))
  }

  @Test func aRegisteredRootDoesNotAuthorizeAnUnknownIdentityAtTheSameDestination() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding())
    let unknown = try rig.entry(record: "foreign-record")
    #expect(throws: ArrivalFailure.unavailable) {
      try files.withPlacement(entry: unknown, destination: rig.file, lifetime: rig.account) {
        Issue.record("An unowned original reached the writer")
        return rig.receipt(unknown)
      }
    }
    #expect(try Data(contentsOf: rig.file) == Fixture.bytes)
  }

  @Test func anUnknownDestinationCannotBorrowARegisteredOwner() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files(), entry = try rig.entry()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding())
    #expect(throws: ArrivalFailure.unavailable) {
      try files.withPlacement(entry: entry, destination: rig.temp.appendingPathComponent("elsewhere"), lifetime: rig.account) {
        Issue.record("An unknown destination reached the writer")
        return rig.receipt(entry)
      }
    }
    #expect(!FileManager.default.fileExists(atPath: rig.locks.directory.path))
  }

  @Test(arguments: ["signing/native", "keys/loose", "settings/assets", "chats/raw", "browser/files"])
  func registeredTransitiveOwnerUsesItsExactOrdinaryWriter(sourceId: String) async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files(), binding = try await rig.binding()
    try files.registerArrivalOwner(sourceId: sourceId, binding: binding)
    let entered = AsyncStream<Void>.makeStream(), finish = Barrier()
    let ordinary = Task {
      try await rig.owner.withArrivalFileEdit {
        entered.continuation.yield(())
        await finish.wait()
      }
    }
    for await _ in entered.stream { break }
    await #expect(throws: ArrivalReceiveFailure.ownerBusy) {
      _ = try await files.reserveArrivalOwner(sourceId: sourceId, entry: try rig.entry(), lifetime: rig.account)
    }
    await finish.open()
    try await ordinary.value
    let reservation = try await files.reserveArrivalOwner(sourceId: sourceId, entry: rig.entry(), lifetime: rig.account)
    let receipt = try reservation.withCommit {
      try files.withPlacement(entry: rig.entry(), destination: rig.file, lifetime: rig.account) { rig.receipt(try rig.entry()) }
    }
    #expect(receipt.recordId == "owned-note")
    await reservation.release()
  }

  @Test func aDifferentLiveOwnerCannotReplaceARegisteredSource() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files(), original = try await rig.binding()
    try files.registerArrivalOwner(sourceId: "owned", binding: original)
    let other = BackendArrivalB1FileAuthority.Binding(roots: [rig.folder], exclusion: .init(),
      account: rig.account, attachment: rig.attachment, check: {})
    #expect(throws: ArrivalFailure.identityMismatch) { try files.registerArrivalOwner(sourceId: "owned", binding: other) }
    try files.registerArrivalOwner(sourceId: "owned", binding: original)
    let held = try await files.reserveArrivalOwner(sourceId: "owned", entry: nil, lifetime: rig.account)
    #expect(throws: ArrivalReceiveFailure.ownerBusy) { try rig.owner.arrivalExclusion.withExclusive {} }
    await held.release()
  }

  @Test func aTransitiveRegistrationCannotShadowTheRetainedW1Cut() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let original = try await rig.binding()
    let files = BackendArrivalB1FileAuthority(locks: rig.locks, source: { _ in original },
      destination: { _, _ in original }, repository: { _, _ in original })
    let other = BackendArrivalB1FileAuthority.Binding(roots: [rig.folder], exclusion: .init(),
      account: rig.account, attachment: rig.attachment, check: {})
    #expect(throws: ArrivalFailure.identityMismatch) { try files.registerArrivalOwner(sourceId: "owned", binding: other) }
  }

  @Test func captureOnlyRegistrationCannotBecomeAPlacementCapability() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files()
    let binding = BackendArrivalB1FileAuthority.Binding(roots: [rig.folder], exclusion: rig.owner.arrivalExclusion,
      account: rig.account, attachment: rig.attachment, check: {})
    try files.registerArrivalOwner(sourceId: "owned", binding: binding)
    let calls = Mutex(0)
    try files.withCapture(sourceId: "owned") { calls.withLock { $0 += 1 } }
    await #expect(throws: ArrivalFailure.unavailable) {
      _ = try await files.reserveArrivalOwner(sourceId: "owned", entry: rig.entry(), lifetime: rig.account)
    }
    #expect(calls.withLock { $0 } == 1)
  }

  @Test(arguments: [false, true])
  func aRetiredAccountOrAttachmentFailsInsideTheFinalCommit(account: Bool) async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding())
    let held = try await files.reserveArrivalOwner(sourceId: "owned", entry: rig.entry(), lifetime: rig.account)
    (account ? rig.account : rig.attachment).invalidate()
    #expect(throws: CancellationError.self) {
      try held.withCommit { try Data("must not write".utf8).write(to: rig.file) }
    }
    #expect(try Data(contentsOf: rig.file) == Fixture.bytes)
    await files.releaseArrivalOwners(lifetime: account ? rig.account : rig.attachment)
    try rig.owner.arrivalExclusion.withExclusive {}
  }

  @Test(arguments: [false, true])
  func multiRootReservationDrainsAcrossAnAwaitWithoutFreeingANewerToken(account: Bool) async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let second = rig.temp.appendingPathComponent("second", isDirectory: true)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
    let files = rig.files()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding(roots: [second, rig.folder]))
    let old = try await files.reserveArrivalOwner(sourceId: "owned", entry: nil, lifetime: rig.account)
    let suspended = AsyncStream<Void>.makeStream(), resume = Barrier()
    let work = Task {
      suspended.continuation.yield(())
      await resume.wait()
      #expect(throws: CancellationError.self) { try old.withCommit {} }
      await old.release()
    }
    for await _ in suspended.stream { break }
    (account ? rig.account : rig.attachment).invalidate()
    await files.releaseArrivalOwners(lifetime: account ? rig.account : rig.attachment)
    let nextAccount = CloudArrivalWriteLifetime(), nextAttachment = CloudArrivalWriteLifetime()
    let next = try await rig.binding(roots: [rig.folder, second], account: nextAccount, attachment: nextAttachment)
    try files.registerArrivalOwner(sourceId: "owned", binding: next)
    let fresh = try await files.reserveArrivalOwner(sourceId: "owned", entry: nil, lifetime: nextAccount)
    await resume.open()
    await work.value
    #expect(throws: ArrivalReceiveFailure.ownerBusy) { try rig.owner.arrivalExclusion.withExclusive {} }
    #expect(throws: ArrivalReceiveFailure.ownerBusy) { _ = try rig.locks.reserve([second], arrival: false) }
    try fresh.withCommit {}
    await fresh.release()
    let ordinary = try rig.locks.reserve([rig.folder, second], arrival: false)
    withExtendedLifetime(ordinary) {}
  }

  @Test func cancellationOfTheReservingTaskCannotAuthorizeItsCommit() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files(), ready = AsyncStream<Void>.makeStream(), finish = Barrier()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding())
    let work = Task {
      let held = try await files.reserveArrivalOwner(sourceId: "owned", entry: rig.entry(), lifetime: rig.account)
      ready.continuation.yield(())
      await finish.wait()
      #expect(throws: CancellationError.self) { try held.withCommit {} }
      await held.release()
    }
    for await _ in ready.stream { break }
    work.cancel()
    await finish.open()
    try await work.value
    try rig.owner.arrivalExclusion.withExclusive {}
  }

  @Test func anOldAttachmentStopCannotRemoveANewAccountRegistration() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding())
    rig.attachment.invalidate()
    let freshAccount = CloudArrivalWriteLifetime(), freshAttachment = CloudArrivalWriteLifetime()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding(account: freshAccount, attachment: freshAttachment))
    await files.releaseArrivalOwners(lifetime: rig.attachment)
    let held = try await files.reserveArrivalOwner(sourceId: "owned", entry: nil, lifetime: freshAccount)
    try held.withCommit {}
    await held.release()
  }

  @Test(arguments: [CloudLocalMark.notOnThisMac, .onlyOnThisMac])
  func durableLocalMarksRefuseReservationWithoutClearingPolicy(mark: CloudLocalMark) async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding())
    try await rig.owner.withArrivalFileEdit { owner in
      try owner.deleteState().putMark(.init(place: "note.txt", mark: mark, at: 100_001))
    }
    await #expect(throws: ArrivalReceiveFailure.ownerBusy) {
      _ = try await files.reserveArrivalOwner(sourceId: "owned", entry: rig.entry(), lifetime: rig.account)
    }
    #expect(try await rig.owner.localMark(path: "note.txt") == mark)
    #expect(try Data(contentsOf: rig.file) == Fixture.bytes)
  }

  @Test func finalChoiceChangeCannotBeUndoneByAReservedArrival() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding())
    let held = try await files.reserveArrivalOwner(sourceId: "owned", entry: rig.entry(), lifetime: rig.account)
    rig.policy.withLock { $0.enabled = false }
    #expect(throws: ArrivalReceiveFailure.ownerBusy) { try held.withCommit {} }
    await held.release()
    #expect(try Data(contentsOf: rig.file) == Fixture.bytes)
  }

  @Test func anOriginalChangedDuringAnAwaitCannotUseAnOlderReservation() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding())
    let held = try await files.reserveArrivalOwner(sourceId: "owned", entry: rig.entry(), lifetime: rig.account)
    rig.policy.withLock { $0.expectedVersion = UUID().uuidString.lowercased() }
    #expect(throws: CloudFailure.versionChanged) { try held.withCommit {} }
    await held.release()
  }

  @Test func wrongAccountIsRejectedBeforeAnyOSReservation() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding())
    await #expect(throws: ArrivalFailure.identityMismatch) {
      _ = try await files.reserveArrivalOwner(sourceId: "owned", entry: rig.entry(), lifetime: .init())
    }
    #expect(!FileManager.default.fileExists(atPath: rig.locks.directory.path))
  }

  @Test func anIncorrectPlacementReceiptIsNotAccepted() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files(), entry = try rig.entry()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding())
    #expect(throws: ArrivalReceiveFailure.ownerVerification) {
      try files.withPlacement(entry: entry, destination: rig.file, lifetime: rig.account) {
        .init(recordId: entry.recordId, versionId: UUID().uuidString.lowercased(), rawSha256: entry.rawSha256, normalizedSha256: nil)
      }
    }
  }

  @Test func sessionOSReservationAlsoExcludesARegisteredTransitiveWriter() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files()
    try files.registerArrivalOwner(sourceId: "browser/files", binding: try await rig.binding())
    let session = try rig.locks.reserve([rig.folder], arrival: false)
    await #expect(throws: ArrivalReceiveFailure.ownerBusy) {
      _ = try await files.reserveArrivalOwner(sourceId: "browser/files", entry: rig.entry(), lifetime: rig.account)
    }
    withExtendedLifetime(session) {}
  }

  @Test func registryRevisionIsComparedByTheRetainedRootOwner() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let registry = try await rig.registry()
    let revision = try registry.arrivalB1RootRevision()
    let files = rig.files()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding(registry: registry, revision: revision))
    _ = try await registry.save(.init(id: "scratch", name: "Scratch", folders: [rig.temp.appendingPathComponent("moved").path]))
    await #expect(throws: Error.self) {
      _ = try await files.reserveArrivalOwner(sourceId: "owned", entry: nil, lifetime: rig.account)
    }
    try rig.owner.arrivalExclusion.withExclusive {}
  }

  @Test func aCurrentRegistryReservationAllowsTheRealFileCommit() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let registry = try await rig.registry()
    let files = rig.files()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding(registry: registry,
      revision: registry.arrivalB1RootRevision()))
    let held = try await files.reserveArrivalOwner(sourceId: "owned", entry: rig.entry(), lifetime: rig.account)
    let result = try held.withCommit {
      try files.withPlacement(entry: rig.entry(), destination: rig.file, lifetime: rig.account) { rig.receipt(try rig.entry()) }
    }
    #expect(result.versionId == Fixture.version)
    await held.release()
  }

  @Test func aMissingHostCapabilityDoesNotReadTheRegisteredSource() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files(), reads = Mutex(0)
    let base = try await rig.binding()
    let unavailable = BackendArrivalB1FileAuthority.Binding(roots: base.roots, exclusion: base.exclusion,
      account: base.account, attachment: base.attachment, resolveDestination: { _ in
        reads.withLock { $0 += 1 }
        return rig.file
      }, validateEntry: { _ in reads.withLock { $0 += 1 } }, preflight: {
        try NativeArrivalB1Files.requireHostedFileAuthority(.object([]))
      }, check: { reads.withLock { $0 += 1 } })
    try files.registerArrivalOwner(sourceId: "hosted", binding: unavailable)
    await #expect(throws: NativeArrivalB1Files.Missing.hostedFileAuthority) {
      _ = try await files.reserveArrivalOwner(sourceId: "hosted", entry: rig.entry(), lifetime: rig.account)
    }
    #expect(reads.withLock { $0 } == 0)
    #expect(!FileManager.default.fileExists(atPath: rig.locks.directory.path))
  }

  @Test func stoppingArrivalKeepsAnOrdinaryOwnerSubscriptionAlive() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files(), changes = Mutex(0)
    let token = await rig.owner.arrivalObserve { changes.withLock { $0 += 1 } }
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding())
    let held = try await files.reserveArrivalOwner(sourceId: "owned", entry: nil, lifetime: rig.account)
    await files.stopArrivalOwners()
    #expect(throws: CancellationError.self) { try held.withCommit {} }
    try await rig.owner.storeWrite("note.txt", bytes: Data("ordinary".utf8), modified: nil,
      expecting: CloudSyncBytes.hash(Fixture.bytes))
    #expect(changes.withLock { $0 } > 0)
    await rig.owner.arrivalUnobserve(token)
    await files.stopArrivalOwners()
  }

  @Test func independentJSONReadbackDoesNotNormalizeAwayAWrongMachinePath() throws {
    let path = try PortablePath(anchor: .deck, segments: ["hooks", "endpoint.conf"])
    let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .deck), localPath: "/synthetic/current")],
      inspect: { _ in .ordinary }, entries: { _ in [] })
    let field = PathField(pointer: "/endpoint", syntax: .json, path: path)
    let wrong = CloudValue(.object([.init("endpoint", .string("/synthetic/old/hooks/endpoint.conf"))]))
    #expect(throws: ArrivalReceiveFailure.ownerVerification) { _ = try paths.readback(wrong, declarations: [field]) }
    let placed = CloudValue(.object([.init("endpoint", .string("/synthetic/current/hooks/endpoint.conf"))]))
    let normalized = try paths.readback(placed, declarations: [field])
    #expect(normalized.raw["endpoint"].string == path.template)
  }

  @Test func acceptedPublicationSurvivesReopeningBeforeVerifiedAcknowledgement() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let pending = try await rig.delete(scope: .cloud)
    let verified = try await ArrivalB9Fixtures.verified(pending.entries, intent: pending.intent, committedAt: 20_000)
    let receipt = try rig.publication(verified.answer)
    _ = try await rig.owner.arrivalW8Perform(.recordPublication(pending, receipt), lease: rig.lease)
    let restarted = try rig.reopenOwner()
    try await restarted.arrivalBindFiles(rig.access())
    guard case .pending(let actions) = try await restarted.arrivalW8Perform(.pending, lease: rig.lease) else {
      Issue.record("The actual keeper lost its pending action")
      return
    }
    #expect(actions.count == 1)
    #expect(actions.first?.publicationReceipt == receipt)
    let keeper = BackendCloudVersionKeeper(root: rig.versions)
    #expect(try keeper.bin(itemKey: "owned-note")?.keptUntil == Int64.max)
    #expect(try Data(contentsOf: rig.file) == Fixture.bytes)
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) {
      _ = try await restarted.arrivalW8Perform(.published(pending, receipt), lease: rig.lease)
    }
    try await BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(verified.index) {
      _ = try await restarted.arrivalW8Perform(.published(pending, receipt), lease: rig.lease)
    }
    guard case .pending(let settled) = try await restarted.arrivalW8Perform(.pending, lease: rig.lease) else {
      Issue.record("The keeper did not return its durable pending list")
      return
    }
    #expect(settled.isEmpty)
    #expect(try keeper.bin(itemKey: "owned-note")?.keptUntil == 2_592_020_000)
  }

  @Test func anotherReceiptCannotAcknowledgeAnAcceptedAction() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let pending = try await rig.delete(scope: .everywhere)
    let verified = try await ArrivalB9Fixtures.verified(pending.entries, intent: pending.intent)
    let receipt = try rig.publication(verified.answer)
    _ = try await rig.owner.arrivalW8Perform(.recordPublication(pending, receipt), lease: rig.lease)
    let wrong = ArrivalIndexPublished(requestId: UUID().uuidString.lowercased(), generation: receipt.generation,
      parentGeneration: receipt.parentGeneration, descriptorHash: receipt.descriptorHash, inventory: receipt.inventory,
      sequence: receipt.sequence, committedAt: receipt.committedAt)
    await #expect(throws: CloudFailure.idReused) {
      _ = try await rig.owner.arrivalW8Perform(.recordPublication(pending, wrong), lease: rig.lease)
    }
    guard case .pending(let pendingAgain) = try await rig.owner.arrivalW8Perform(.pending, lease: rig.lease) else {
      Issue.record("Pending action disappeared on a mismatched receipt")
      return
    }
    #expect(pendingAgain.first?.publicationReceipt == receipt)
  }

  @Test func catalogKeepsNeverPlacedOriginalMetadataWithoutInventingALocalHead() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    try await rig.owner.arrivalBindFiles(rig.access())
    let entry = try rig.entry()
    _ = try await rig.owner.arrivalW8Perform(.catalog([entry]), lease: rig.lease)
    let custody = try await rig.owner.arrivalFileCustody()
    #expect(try custody.currentEntries().isEmpty)
    #expect(try custody.manualEntry(entry.recordId) == nil)
    // Replayed metadata is accepted, while a changed original under the same id is refused.
    _ = try await rig.owner.arrivalW8Perform(.catalog([entry]), lease: rig.lease)
    let altered = try rig.entry(text: "different original")
    await #expect(throws: CloudFailure.idReused) {
      _ = try await rig.owner.arrivalW8Perform(.catalog([altered]), lease: rig.lease)
    }
  }

  @Test func aDeclinedFinalGrantCannotClearFileIntent() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let pending = try await rig.delete(scope: .cloud)
    let denied = BackendArrivalW8Delete.Lease(account: rig.account, attachment: rig.deleteAttachment, allowed: { _ in false })
    let verified = try await ArrivalB9Fixtures.verified(pending.entries, intent: pending.intent)
    let receipt = try rig.publication(verified.answer)
    await #expect(throws: BackendArrivalW8Delete.Failure.changed) {
      _ = try await rig.owner.arrivalW8Perform(.recordPublication(pending, receipt), lease: denied)
    }
    guard case .pending(let actions) = try await rig.owner.arrivalW8Perform(.pending, lease: rig.lease) else {
      Issue.record("Grant refusal cleared durable intent")
      return
    }
    #expect(actions.first?.publicationReceipt == nil)
  }

  @Test func AIRefusalOccursBeforeAnyBinOwnerOrHistoryRead() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let pending = try await rig.delete(scope: .cloud)
    #expect(!pending.entries.isEmpty)
    let reads = Mutex(0)
    let deletion = BackendArrivalW8Delete(subject: ArrivalB9Fixtures.subject, deviceId: Fixture.device, lifetime: rig.account,
      ports: .init(check: {}, syncEnabled: { _ in true }, mark: { _, _ in nil }, target: { _ in nil },
        owners: { reads.withLock { $0 += 1 }; return ["cloud-folder": rig.owner] },
        manuals: { reads.withLock { $0 += 1 }; return [] }, history: { _, _ in
          reads.withLock { $0 += 1 }
          throw ArrivalFailure.unavailable
        }, publish: { _, _ in throw ArrivalFailure.unavailable }, sourceChanged: { _ in }, macName: { _ in "Scratch" }))
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await deletion.retainedGroups(projectId: nil, allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await deletion.putBack("group", projectId: nil, allowBin: false) }
    #expect(reads.withLock { $0 } == 0)
    await deletion.stop()
  }

  @Test func receiveStageDrainsOnlyItsOwnSyntheticMaterial() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let stage = try ArrivalPinnedRangeStage(directory: rig.temp.appendingPathComponent("receive"),
      subject: ArrivalB9Fixtures.subject, unlock: StageUnlock(), lifetime: rig.account)
    let original = ArrivalPinnedRangeStage.Original(sourceId: "owned", originalId: Fixture.version,
      rawBytes: Int64(Fixture.bytes.count), rawSha256: CloudSyncBytes.hash(Fixture.bytes), storageClass: .brain, keyEpoch: 1)
    let id = try await stage.begin(original)
    try await stage.accept(stageId: id, offset: 0, bytes: Fixture.bytes)
    #expect(try await stage.finish(stageId: id) == original)
    rig.account.invalidate()
    await stage.drain()
    await #expect(throws: Error.self) { _ = try await stage.read(stageId: id, offset: 0, maximumBytes: 1) }
    #expect(try Data(contentsOf: rig.file) == Fixture.bytes)
  }

  @Test(arguments: ["off", "legacy", "free", "absent-owner", "absent-resolver"])
  func factoryAdmissionNeverOpensTransitiveOwners(mode: String) async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let calls = Mutex(0), http = Counter()
    let shared = try await admissionContext(rig.temp.appendingPathComponent("account"), mode: mode, http: http)
    let resolve: (@MainActor @Sendable () async throws -> BackendArrivalW1Projects.Ports)?
    if mode == "absent-resolver" { resolve = nil }
    else {
      resolve = {
        calls.withLock { $0 += 1 }
        throw ArrivalFailure.unavailable
      }
    }
    let attachment = try await NativeArrivalW1ProjectsFactory.make(shared: shared,
      ownersAvailable: mode != "absent-owner", resolve: resolve)
    #expect(attachment.sourceKinds.isEmpty)
    #expect(attachment.placementKinds.isEmpty)
    #expect(attachment.source == nil)
    #expect(attachment.placement == nil)
    #expect(calls.withLock { $0 } == 0)
    #expect(http.value.withLock { $0 } == 0)
    await attachment.stop()
    await shared.engine.stop()
  }

  @Test(arguments: [false, true])
  func registeredOwnerEvidenceDistinguishesFailedRootsFromTrueZero(missing: Bool) async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    try FileManager.default.removeItem(at: rig.file)
    if missing { try FileManager.default.removeItem(at: rig.folder) }
    let result = try await rig.scan()
    let coverage: BackendArrivalDelegatedEvidence.Coverage
    if missing {
      #expect(!result.complete)
      #expect(!result.failures.isEmpty)
      coverage = .failed(code: "root_unverified")
    } else {
      #expect(result.complete)
      let inventory = try result.inventory(kind: "cloud-folder")
      #expect(inventory.count.value == 0)
      coverage = .complete(items: inventory.count.value, bytes: inventory.bytes.value, root: inventory.root)
    }
    let facts = [BackendArrivalDelegatedEvidence.Fact(sourceId: result.sourceId, kind: "cloud-folder", projectId: nil, coverage: coverage)]
    try BackendArrivalDelegatedEvidence.validate(facts, expectedSourceIds: ["owned"])
    #expect(throws: Error.self) { try BackendArrivalDelegatedEvidence.validate(facts, expectedSourceIds: ["owned", "unactivated"]) }
  }

  @Test func immutableOriginalMismatchIsRejectedBeforeAPlacementCallback() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let custody = try await rig.owner.arrivalFileCustody(), known = try rig.entry()
    try rig.owner.arrivalExclusion.withExclusive {
      try custody.adopt(known, fingerprint: CloudSyncBytes.hash(try CloudWire.canonical(known.payload) + Data(known.rawSha256.utf8)), place: "note.txt")
    }
    let files = rig.files()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding())
    let altered = try rig.entry(text: "different bytes under the same original")
    #expect(throws: CloudFailure.idReused) {
      try files.withPlacement(entry: altered, destination: rig.file, lifetime: rig.account) {
        Issue.record("A changed body reached the real writer")
        return rig.receipt(altered)
      }
    }
    #expect(try Data(contentsOf: rig.file) == Fixture.bytes)
  }

  @Test func inheritedCaptureWitnessExpiresWithItsSynchronousCallback() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files(), finish = Barrier()
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding())
    var inherited: Task<Void, Never>?
    try files.withCapture(sourceId: "owned") {
      inherited = Task {
        await finish.wait()
        #expect(throws: CancellationError.self) {
          try files.withCapture(sourceId: "owned") { Issue.record("An expired capture witness was accepted") }
        }
      }
      // Same-stack transitive capture still shares the true acquired writer.
      try files.withCapture(sourceId: "owned") {}
    }
    await finish.open()
    await inherited?.value
    try rig.owner.arrivalExclusion.withExclusive {}
  }

  @Test func inheritedAccountWitnessCannotOutliveAnAcquiredMutation() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let finish = Barrier()
    var inherited: Task<Void, Never>?
    try BackendArrivalB1FileAuthority.withMutation(account: rig.account) {
      inherited = Task {
        await finish.wait()
        #expect(throws: CancellationError.self) {
          try BackendArrivalB1FileAuthority.withMutation(account: rig.account) { Issue.record("An expired account witness was accepted") }
        }
      }
    }
    await finish.open()
    await inherited?.value
    try rig.account.withMutation {}
  }

  @Test func wrongHistoricalMaterialRefusesBeforeTheShapeRestorerOrStageIsOpened() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files(), stageDirectory = rig.temp.appendingPathComponent("untouched-stage")
    try files.registerArrivalOwner(sourceId: "owned", binding: try await rig.binding())
    let stage = try ArrivalPinnedRangeStage(directory: stageDirectory, subject: ArrivalB9Fixtures.subject,
      unlock: StageUnlock(), lifetime: rig.account)
    let wrong = ArrivalPinnedRangeStage.Original(sourceId: "owned", originalId: Fixture.version,
      rawBytes: 0, rawSha256: CloudSyncBytes.hash(Data()), storageClass: .brain, keyEpoch: 1)
    await #expect(throws: ArrivalFailure.identityMismatch) {
      _ = try await files.restoreArrivalOriginal(entry: rig.entry(), original: wrong, destination: rig.file,
        stage: stage, lifetime: rig.account)
    }
    #expect(try Data(contentsOf: rig.file) == Fixture.bytes)
    #expect(!FileManager.default.fileExists(atPath: stageDirectory.path))
    await stage.drain()
  }

  @Test(arguments: [false, true])
  func aSecretWriterNeedsBothItsAccountAndAttachmentAtTheActualFileCommit(accountCancelled: Bool) async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files(), secretAttachment = CloudArrivalWriteLifetime()
    try files.registerArrivalOwner(sourceId: "keys/loose", binding: try await rig.binding())
    let authority = BackendArrivalW3Keys.MutationAuthority(account: rig.account, attachment: secretAttachment)
    (accountCancelled ? rig.account : secretAttachment).invalidate()
    try BackendArrivalW3Keys.$mutationAuthority.withValue(authority) {
      #expect(throws: CancellationError.self) {
        try files.withPlacement(entry: rig.entry(), destination: rig.file, lifetime: rig.account) {
          Issue.record("A retired secret writer reached file publication")
          return rig.receipt(try rig.entry())
        }
      }
    }
    #expect(try Data(contentsOf: rig.file) == Fixture.bytes)
  }

  @Test(arguments: [false, true])
  func keeperBorrowingRequiresTheExactRegisteredOrdinaryGate(wrongGate: Bool) async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files(), binding = try await rig.binding(), entry = try rig.entry()
    let custody = try await rig.owner.arrivalFileCustody()
    try rig.owner.arrivalExclusion.withExclusive {
      try custody.adopt(entry, fingerprint: CloudSyncBytes.hash(try CloudWire.canonical(entry.payload) + Data(entry.rawSha256.utf8)), place: "note.txt")
    }
    try files.registerArrivalOwner(sourceId: "owned", binding: binding)
    let access = BackendArrivalB1FileAuthority.OwnerAccess(id: binding.ownerId, account: rig.account,
      generation: rig.attachment, attachment: rig.attachment, kinds: ["cloud-folder"], check: {},
      target: { _ in .init(root: rig.folder, segments: ["note.txt"], mode: 0o600) }, choice: { _ in true },
      exclusion: wrongGate ? .init() : rig.owner.arrivalExclusion, requiresRootReservation: true)
    let actor = CloudDeleteActor(by: .person, mac: Fixture.device, macName: "Synthetic", at: 101_000, group: UUID().uuidString.lowercased())
    let item = CloudDeleteItem(id: entry.recordId, kind: rig.owner.profile.keeperKind, name: "note.txt", place: "note.txt")
    #expect(throws: ArrivalFailure.unavailable) {
      _ = try custody.perform(.delete([item], [entry], .cloud, actor), lease: rig.lease, access: access)
    }
    let held = try await files.reserveArrivalOwner(sourceId: "owned", entry: entry, lifetime: rig.account)
    if wrongGate {
      #expect(throws: ArrivalFailure.unavailable) {
        _ = try custody.perform(.delete([item], [entry], .cloud, actor), lease: rig.lease, access: access, reservation: held)
      }
      #expect(try custody.mark(entry) == nil)
    } else {
      let answer = try custody.perform(.delete([item], [entry], .cloud, actor), lease: rig.lease, access: access, reservation: held)
      guard case .group = answer else { Issue.record("The reserved keeper did not commit its action"); await held.release(); return }
      #expect(try custody.mark(entry)?.mark == .onlyOnThisMac)
    }
    await held.release()
    #expect(try Data(contentsOf: rig.file) == Fixture.bytes)
  }

  @Test func repositoryStopRetainsBothFileAndSessionExclusionUntilTheActualWorkDrains() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let registry = try await rig.registry()
    let binding = try await rig.binding(registry: registry, revision: registry.arrivalB1RootRevision())
    let files = BackendArrivalB1FileAuthority(locks: rig.locks,
      source: { _ in binding }, destination: { _, _ in binding }, repository: { _, _ in binding })
    let entered = AsyncStream<Void>.makeStream(), finish = Barrier(), stopped = Counter()
    let work = Task {
      try await files.withRepository(key: .init(projectId: "scratch", rootId: "root", repoId: "repository"),
        roots: [PortablePath(anchor: .project, projectId: "scratch", rootId: "root")],
        authority: .init(account: rig.account, attachment: rig.attachment)) {
          entered.continuation.yield(())
          await finish.wait()
          throw ArrivalFailure.unavailable
        }
    }
    for await _ in entered.stream { break }
    let stopping = Task {
      await files.releaseArrivalOwners(lifetime: rig.attachment)
      stopped.value.withLock { $0 += 1 }
    }
    await Task.yield()
    #expect(stopped.value.withLock { $0 } == 0)
    #expect(throws: ArrivalReceiveFailure.ownerBusy) { try rig.owner.arrivalExclusion.withExclusive {} }
    #expect(throws: ArrivalReceiveFailure.ownerBusy) { _ = try rig.locks.reserve([rig.folder], arrival: false) }
    await finish.open()
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await work.value }
    await stopping.value
    #expect(stopped.value.withLock { $0 } == 1)
    try rig.owner.arrivalExclusion.withExclusive {}
    let ordinary = try rig.locks.reserve([rig.folder], arrival: false)
    withExtendedLifetime(ordinary) {}
  }

  @Test func twoSourceRegistrationsCannotMakeADestinationAmbiguousEvenWithOneGate() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files(), binding = try await rig.binding()
    try files.registerArrivalOwner(sourceId: "declared-a", binding: binding)
    try files.registerArrivalOwner(sourceId: "declared-b", binding: binding)
    #expect(throws: ArrivalFailure.identityMismatch) {
      try files.withPlacement(entry: rig.entry(), destination: rig.file, lifetime: rig.account) {
        Issue.record("A path alias chose between two source identities")
        return rig.receipt(try rig.entry())
      }
    }
    #expect(try Data(contentsOf: rig.file) == Fixture.bytes)
  }

  @Test func aLocallyRememberedOriginalStillNeedsUploadUntilPublicationIsRecorded() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let custody = try await rig.owner.arrivalFileCustody(), shape = try rig.entry()
    let fingerprint = CloudSyncBytes.hash(try CloudWire.canonical(shape.payload) + Data(shape.rawSha256.utf8))
    try rig.owner.arrivalExclusion.withExclusive {
      let first = try custody.version(record: shape.recordId, fingerprint: fingerprint, stamp: shape.modifiedAt, place: "note.txt")
      let local = try rig.entry(version: first.id)
      try custody.remember(local, fingerprint: fingerprint, published: false)
      let retry = try custody.version(record: shape.recordId, fingerprint: fingerprint, stamp: 999_999, place: "note.txt")
      #expect(retry.id == first.id)
      #expect(retry.published == nil)
      try custody.remember(local, fingerprint: fingerprint, published: true)
      let accepted = try custody.version(record: shape.recordId, fingerprint: fingerprint, stamp: 999_999, place: "note.txt")
      #expect(accepted.id == first.id)
      #expect(accepted.published == local)
    }
  }

  @Test func keeperComparesItsExpectedHeadInsideTheAcquiredCommit() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files(), binding = try await rig.binding(), original = try rig.entry()
    let custody = try await rig.owner.arrivalFileCustody()
    let fingerprint = CloudSyncBytes.hash(try CloudWire.canonical(original.payload) + Data(original.rawSha256.utf8))
    try rig.owner.arrivalExclusion.withExclusive { try custody.adopt(original, fingerprint: fingerprint, place: "note.txt") }
    try files.registerArrivalOwner(sourceId: "owned", binding: binding)
    let held = try await files.reserveArrivalOwner(sourceId: "owned", entry: original, lifetime: rig.account)
    let changed = try rig.entry(version: UUID().uuidString.lowercased())
    try held.withCommit { try custody.adopt(changed, fingerprint: fingerprint, place: "note.txt") }
    let access = BackendArrivalB1FileAuthority.OwnerAccess(id: binding.ownerId, account: rig.account, generation: rig.attachment,
      attachment: rig.attachment, kinds: ["cloud-folder"], check: {},
      target: { _ in .init(root: rig.folder, segments: ["note.txt"], mode: 0o600) }, choice: { _ in true },
      exclusion: rig.owner.arrivalExclusion, requiresRootReservation: true)
    #expect(throws: CloudFailure.versionChanged) {
      _ = try custody.perform(.useVersion(original.recordId, original.versionId), lease: rig.lease, access: access, reservation: held)
    }
    await held.release()
    #expect(try Data(contentsOf: rig.file) == Fixture.bytes)
  }

  @Test func symlinkReadbackChecksItsParentsWithoutFollowingTheManagedLeaf() throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let link = rig.folder.appendingPathComponent("shortcut")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "note.txt")
    let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .deck), localPath: rig.folder.path)])
    let portableLink = try PortablePath(anchor: .deck, segments: ["shortcut"])
    let target = try PortablePath(anchor: .deck, segments: ["note.txt"])
    #expect(try paths.relativeLink(from: portableLink, to: target) == .ready("note.txt"))
    #expect(throws: ArrivalPathFailure.unsafeParent) { _ = try paths.project(portableLink) }
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "note.txt")
  }

  @Test func ordinaryWriterExclusionPrecedesEveryMutableOwnerCheck() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = rig.files(), base = try await rig.binding(), reads = Mutex(0)
    let binding = BackendArrivalB1FileAuthority.Binding(roots: base.roots, exclusion: base.exclusion,
      account: base.account, attachment: base.attachment, resolveDestination: base.resolveDestination,
      validateEntry: { _ in reads.withLock { $0 += 1 } }, check: { reads.withLock { $0 += 1 } })
    try files.registerArrivalOwner(sourceId: "owned", binding: binding)
    let entered = AsyncStream<Void>.makeStream(), finish = Barrier()
    let ordinary = Task {
      try await rig.owner.withArrivalFileEdit {
        entered.continuation.yield(())
        await finish.wait()
      }
    }
    for await _ in entered.stream { break }
    await #expect(throws: ArrivalReceiveFailure.ownerBusy) {
      _ = try await files.reserveArrivalOwner(sourceId: "owned", entry: rig.entry(), lifetime: rig.account)
    }
    #expect(reads.withLock { $0 } == 0)
    await finish.open()
    try await ordinary.value
  }

  private func admissionContext(_ root: URL, mode: String, http: Counter) async throws -> BackendArrivalComposition.AttachmentContext {
    let base = try #require(URL(string: "https://g2.test/v1"))
    let issuer = "https://identity.test/auth/v1"
    let configuration = try CloudAccountConfiguration(baseURL: base, issuer: issuer,
      websiteStartURL: #require(URL(string: "https://g2.test/start")), storeAuthURL: #require(URL(string: issuer)),
      publishableKey: "fixture-public", deviceLabel: "Synthetic", appVersion: "fixture", environment: .fixture)
    let identity = BackendCloudAccountIdentity(configuration: configuration,
      store: .init(read: { nil }, write: { _ in }, remove: {}), http: NoHTTP(calls: http))
    let now = Int64(Date().timeIntervalSince1970)
    let claims = CloudValue(.object([
      .init("iss", .string(issuer)), .init("sub", .string(ArrivalB9Fixtures.subject)), .init("role", .string("authenticated")),
      .init("aud", .string("authenticated")), .init("iat", .number(Double(now))), .init("exp", .number(Double(now + 3600))),
      .init("session_id", .string(ArrivalB9Fixtures.group))
    ]))
    let session = CloudAuthSession(accessToken: "fixture." + BackendCloudAccountIdentity.base64(try CloudWire.canonical(claims)) + ".fixture",
      refreshToken: "fixture-refresh", expiresAt: (now + 3600) * 1000,
      user: .init(id: ArrivalB9Fixtures.subject, displayName: "Synthetic"), capabilities: .closed)
    try await identity.install(session)
    let device = try await identity.deviceRegistration()
    let capabilities = ArrivalCapabilities(requestId: ArrivalB9Fixtures.request, protocolName: CloudArrivalWire.protocolName,
      enabled: mode != "off", storageEntitled: mode != "free",
      formats: mode == "legacy" ? [] : [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
      maxPartBytes: try .init(67_108_864), maxParts: 10_000, transfersPerDevice: 8, transfersPerAccount: 32,
      openUploadsPerDevice: 16, controlBodyBytes: 4_194_304, storageLimitBytes: try .init(1_000_000), storedBytes: .zero,
      reservedBytes: .zero, unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
    let subject = CloudSubject(issuer: issuer, sub: ArrivalB9Fixtures.subject)
    let transport = try CloudArrivalTransport(endpoint: .init(base: base, environment: .test, objectHosts: ["g2.test"]),
      subject: subject, auth: identity, http: NoHTTP(calls: http))
    let local = BackendCloudSecretsProtectedStore(subject: subject, deviceId: device.deviceId, read: { nil }, write: { _ in })
    let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
      sessionId: ArrivalB9Fixtures.group, capabilities: capabilities, transport: transport,
      brain: { _ in Data(repeating: 7, count: 32) }, local: local, approved: { false })
    let records = BackendArrivalComposition.Records(resolve: { _, _ in throw ArrivalFailure.unavailable }, current: { true },
      keyEpoch: { 1 }, disposition: { _ in .required })
    let engine = try BackendArrivalComposition.Engine(subject: subject.sub, directory: root, transport: transport, unlock: unlock, records: records)
    return .init(subject: subject.sub, device: device, directory: root, capabilities: capabilities, transport: transport,
      engine: engine, lifetime: .init(), current: { true })
  }

  private final class Counter: @unchecked Sendable {
    let value = Mutex(0)
  }

  private struct NoHTTP: BackendCloudAccountHTTP, ArrivalHTTPPort {
    let calls: Counter
    func send(_ request: BackendCloudAccountRequest) throws -> BackendCloudAccountResponse {
      calls.value.withLock { $0 += 1 }
      throw ArrivalFailure.unavailable
    }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> ArrivalHTTPResponse {
      calls.value.withLock { $0 += 1 }
      throw ArrivalFailure.unavailable
    }
  }

  private actor Barrier {
    private var openValue = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
      if openValue { return }
      await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
      openValue = true
      let pending = waiters
      waiters.removeAll()
      for waiter in pending { waiter.resume() }
    }
  }

  private struct StageUnlock: ArrivalUnlockPort {
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
      guard keyEpoch == 1 else { throw ArrivalFailure.unavailable }
      return Data(repeating: 41, count: 32)
    }
  }

  private final class Fixture: @unchecked Sendable {
    static let device = ArrivalB9Fixtures.device
    static let version = "30000000-0000-4000-8000-000000000044"
    static let bytes = Data("kept original".utf8)
    let temp: URL
    let folder: URL
    let file: URL
    let versions: URL
    let locks: BackendArrivalB1FileAuthority.Locks
    let owner: BackendCloudFolder
    let account = CloudArrivalWriteLifetime()
    let attachment = CloudArrivalWriteLifetime()
    let deleteAttachment = CloudArrivalWriteLifetime()
    let policy = Mutex(Policy())
    let custodyValue = Mutex<BackendArrivalB1FileAuthority.Custody?>(nil)
    struct Policy {
      var enabled = true
      var expectedVersion = Fixture.version
    }
    var lease: BackendArrivalW8Delete.Lease { .init(account: account, attachment: deleteAttachment) }
    init() throws {
      // In the tests' own folder of the home folder, where his real data lies too. Beside the test bundle it followed the
      // build area (since 26 Dec behind the link /tmp), and SQLite's "no links" open refuses a path with a link in it.
      temp = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Terminal Deck/.terminaldeck-tests/cloud-test-20261112", isDirectory: true)
        .resolvingSymlinksInPath().appendingPathComponent("arrival-g2-" + UUID().uuidString)
      folder = temp.appendingPathComponent("owned", isDirectory: true)
      file = folder.appendingPathComponent("note.txt")
      versions = temp.appendingPathComponent("versions", isDirectory: true)
      locks = .init(directory: temp.appendingPathComponent("locks", isDirectory: true))
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try Self.bytes.write(to: file)
      try FileManager.default.setAttributes([.posixPermissions: 0o600, .modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: file.path)
      owner = try BackendCloudFolder(deviceId: Self.device, folder: folder, stateRoot: temp.appendingPathComponent("state"),
        versionsRoot: versions, everyMacUnderstands: { true }, arrivalLocks: locks)
    }
    func registry() async throws -> BackendPROJRegistry {
      let registry = BackendPROJRegistry(fileURL: temp.appendingPathComponent("projects.json"))
      _ = try await registry.save(.init(id: "scratch", name: "Scratch", folders: [folder.path]))
      let hash = CloudSyncBytes.hash(Data(("https://g2.test\n" + ArrivalB9Fixtures.subject).utf8))
      let legacy = try CloudBrainAgentsAccount(subjectHash: hash, deviceID: Self.device)
      let records = try CloudBrainAgentsStore(directory: legacy.directory(owner: temp, namespace: "projects"), account: legacy, clock: .service { 100_000 })
      let marks = BackendCloudLeanProjects(registry: registry, deleteStateRoot: temp.appendingPathComponent("project-marks"))
      _ = try marks.adapter(store: records, account: legacy,
        origins: CloudBrainRecordOrigins(cloudFolder: temp.appendingPathComponent("cloud"), account: hash))
      let fence = BackendArrivalW6Background.Fence(account: account, local: attachment, current: {})
      try await registry.arrivalB8Bind(.init(subject: ArrivalB9Fixtures.subject, device: Self.device, epoch: 1,
        directory: temp.appendingPathComponent("cloud/" + hash + "/arrival"), fence: fence, required: { _ in true }))
      _ = try await registry.arrivalB8Capture(device: Self.device, epoch: 1, fence: fence)
      return registry
    }
    func remove() {
      do { try FileManager.default.removeItem(at: temp) }
      catch { Issue.record("Synthetic owner cleanup failed") }
    }
    func scan() async throws -> BackendArrivalProjects.Result {
      let files = self.files(), custody = try await owner.arrivalFileCustody()
      try files.registerArrivalOwner(sourceId: "owned", binding: try await binding())
      let root = try BackendArrivalProjects.Root(sourceId: "owned", local: folder,
        path: PortablePath(anchor: .deck, segments: ["owned"]), kind: "cloud-folder")
      let ports = BackendArrivalProjects.Ports(ownership: { _, _ in .content },
        protect: { .init(storageClass: .brain, content: .file($0.local)) },
        version: { record, fingerprint, stamp in try custody.version(record: record, fingerprint: fingerprint, stamp: stamp, place: "note.txt") },
        portableLink: { _, _ in throw ArrivalPathFailure.unknownRoot })
      var result: BackendArrivalProjects.Result?
      try files.withCapture(sourceId: "owned") { result = BackendArrivalProjects.scanOwned(root: root, ports: ports, brainEpoch: 1, secretsEpoch: 1) }
      guard let result else { throw ArrivalFailure.unavailable }
      return result
    }
    func reopenOwner() throws -> BackendCloudFolder {
      try BackendCloudFolder(deviceId: Self.device, folder: folder, stateRoot: temp.appendingPathComponent("state"),
        versionsRoot: versions, everyMacUnderstands: { true }, arrivalLocks: locks)
    }
    func files() -> BackendArrivalB1FileAuthority {
      .init(locks: locks, source: { _ in throw ArrivalFailure.unavailable },
        destination: { _, _ in throw ArrivalFailure.unavailable }, repository: { _, _ in throw ArrivalFailure.unavailable })
    }
    func entry(text: String? = nil, record: String = "owned-note", version: String = Fixture.version) throws -> ArrivalEntry {
      let bytes = text.map { Data($0.utf8) } ?? Self.bytes
      let path = try PortablePath(anchor: .deck, segments: ["owned", "note.txt"])
      return try .init(kind: "cloud-folder", recordId: record, projectId: nil, rootId: nil, versionId: version,
        parents: [], originDeviceId: Self.device, modifiedAt: 100_000, storageClass: .brain, keyEpoch: 1, platforms: [.macos],
        path: path, payloadType: "td-arrival-file-1", payload: .init(.object([
          .init("file", NativeRPCValue.parseJSON(CloudWire.canonical(path))), .init("type", .string("file")),
          .init("mode", .number(384)), .init("mtime", .number(100_000))
        ])), rawBytes: ArrivalCounter(Int64(bytes.count)), rawSha256: CloudSyncBytes.hash(bytes), slices: [])
    }
    func receipt(_ entry: ArrivalEntry) -> ArrivalPlacementReceipt {
      .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256)
    }
    func binding(roots: [URL]? = nil, account: CloudArrivalWriteLifetime? = nil, attachment: CloudArrivalWriteLifetime? = nil,
      registry: BackendPROJRegistry? = nil, revision: String? = nil) async throws -> BackendArrivalB1FileAuthority.Binding {
      let custody = try await owner.arrivalFileCustody()
      custodyValue.withLock { $0 = custody }
      return .init(roots: roots ?? [folder], exclusion: owner.arrivalExclusion, account: account ?? self.account,
        attachment: attachment ?? self.attachment, resolveDestination: { [self] entry in
          guard entry.recordId == "owned-note", entry.kind == "cloud-folder" else { throw ArrivalReceiveFailure.unsupportedPlacement }
          return file
        }, validateEntry: { [self] entry in
          guard let entry else { return }
          try policy.withLock { value in
            guard value.enabled, try custody.disposition(place: "note.txt") == .required else {
              throw ArrivalReceiveFailure.ownerBusy
            }
            guard entry.versionId == value.expectedVersion else { throw CloudFailure.versionChanged }
            try custody.requireArrivalOriginal(entry)
          }
        }, registry: registry, projectIds: registry == nil ? [] : ["scratch"], expectedRootRevision: revision,
        check: {})
    }
    func access() -> BackendArrivalB1FileAuthority.OwnerAccess {
      .init(id: UUID(), account: account, generation: attachment, attachment: attachment, kinds: ["cloud-folder"],
        check: {}, target: { [self] _ in .init(root: folder, segments: ["note.txt"], mode: 0o600) }, choice: { _ in true },
        exclusion: owner.arrivalExclusion)
    }
    func delete(scope: CloudDeleteScope) async throws -> BackendArrivalW8Delete.PendingPublication {
      let entry = try entry(), custody = try await owner.arrivalFileCustody()
      try owner.arrivalExclusion.withExclusive {
        try custody.adopt(entry, fingerprint: CloudSyncBytes.hash(try CloudWire.canonical(entry.payload) + Data(entry.rawSha256.utf8)), place: "note.txt")
      }
      try await owner.arrivalBindFiles(access())
      let item = CloudDeleteItem(id: entry.recordId, kind: owner.profile.keeperKind, name: "note.txt", place: "note.txt")
      let actor = CloudDeleteActor(by: .person, mac: Self.device, macName: "Synthetic owner", at: 101_000, group: UUID().uuidString.lowercased())
      _ = try await owner.arrivalW8Perform(.delete([item], [entry], scope, actor), lease: lease)
      guard case .pending(let pending) = try await owner.arrivalW8Perform(.pending, lease: lease), let first = pending.first else {
        throw ArrivalFailure.unavailable
      }
      return first
    }
    func publication(_ answer: ArrivalIndexAnswer) throws -> ArrivalIndexPublished {
      guard let at = answer.committedAt else { throw ArrivalFailure.invalidWire }
      return .init(requestId: answer.requestId, generation: answer.generation, parentGeneration: try .init(answer.generation.value - 1),
        descriptorHash: answer.descriptorHash, inventory: answer.inventory, sequence: try .init(9), committedAt: at)
    }
  }
}
