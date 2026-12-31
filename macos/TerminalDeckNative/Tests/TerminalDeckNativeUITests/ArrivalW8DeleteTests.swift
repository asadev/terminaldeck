import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Synthetic accounts, device-local files, encrypted keeper and authenticated history only.
/// WRITE-ONLY wave: these declarations have not been compiled or executed by this lane.
@Suite(.serialized)
struct ArrivalW8DeleteTests {
  private static let device = "88888888-8888-4888-8888-888888888888"
  private static let otherDevice = "99999999-9999-4999-8999-999999999999"
  private static let group = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
  private static let version = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
  private static let now: Int64 = 1_800_000_000_000

  @Test @MainActor func fixedRuntimeNameConformsOnlyToTheDeleteFactory() throws {
    let factory = try #require(NSClassFromString("TDArrivalW8DeleteFactory") as? any NativeArrivalDeleteFactory.Type)
    #expect(ObjectIdentifier(factory) == ObjectIdentifier(NativeArrivalW8DeleteFactory.self))
    #expect(NSClassFromString("TDArrivalW8DeleteFactory") as? any NativeArrivalCodeFactory.Type == nil)
    #expect(NativeArrivalWave.factories(discover: { _ in nil }).isEmpty)
  }

  @Test @MainActor func activeAttachmentBindsTheExistingManualPresentation() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let presentation = NativeArrivalWavePresentation()
    let attachment = NativeArrivalW8DeleteFactory.attachment(coordinator: f.coordinator, presentation: presentation)
    #expect(attachment.id == "w8")
    #expect(attachment.source == nil)
    #expect(attachment.placement == nil)
    #expect(attachment.removal != nil)
    try await attachment.start()
    let model = try await presentation.contents(.empty, [:], true).model
    #expect(model.items.map(\.id) == ["file-one"])
    #expect(await presentation.deleteOwners().keys.contains("synthetic"))
    let opened = try await presentation.open(Self.row(), nil, true)
    #expect(opened?.text == "Synthetic content")
    await attachment.stop()
  }

  @Test(arguments: [false, true]) @MainActor
  func absentProductionOwnersNeverReadAStoreOrInstallHooks(serviceEnabled: Bool) async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let context = try await Self.noOwnersContext(root: root, enabled: serviceEnabled)
    let before = try FileManager.default.contentsOfDirectory(atPath: root.path)
    let attachment = try await NativeArrivalW8DeleteFactory.make(context)
    #expect(attachment.id == "w8")
    #expect(attachment.removal == nil)
    #expect(attachment.manual == nil)
    try await attachment.start()
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == before)
    await attachment.stop()
    await context.shared.engine.stop()
  }

  @Test(arguments: [CloudLocalMark.notOnThisMac, .onlyOnThisMac])
  func durableMarksSurviveReopenAndRemoteNewerVersion(_ mark: CloudLocalMark) async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    try await f.owner.setMark(mark, at: Self.now)
    let reopened = SyntheticOwner(root: f.root, account: "account-a", device: Self.device)
    let entry = try Self.entry(version: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")
    let saved = try await reopened.arrivalW8Mark(entry, lease: await f.coordinator.lease)
    #expect(saved?.mark == mark)
    let disposition = try await f.coordinator.disposition(entry)
    #expect(disposition == (mark == .notOnThisMac ? .notOnThisDevice : .onlyOnThisDevice))
    #expect(await f.state.publications.isEmpty)
  }

  @Test func wipedAndOtherAccountDevicesDoNotInheritMarksOrChoices() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    try await f.owner.setMark(.notOnThisMac, at: Self.now)
    let other = SyntheticOwner(root: f.root, account: "account-b", device: Self.otherDevice)
    let lease = await f.coordinator.lease
    #expect(try await other.arrivalW8Mark(Self.entry(), lease: lease) == nil)
    #expect(CloudSyncChoices.load(f.root.appendingPathComponent("new-device/sync-choices.json")).off.isEmpty)
  }

  @Test func syncOffIsLocalAndDoesNotCallMarksOrPublish() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    try CloudSyncChoices(off: [.codeBackup]).save(f.choices)
    let before = await f.owner.markReads
    #expect(try await f.coordinator.disposition(Self.entry()) == .syncOff)
    #expect(await f.owner.markReads == before)
    #expect(await f.state.publications.isEmpty)
  }

  @Test(arguments: [false, true])
  func failedAndIncompleteScansRetainKnownCatalogAndNeverDelete(throwDuringRead: Bool) async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let source = FailedSource(throwDuringRead: throwDuringRead)
    if throwDuringRead {
      let snapshot = try await source.snapshot(projectId: nil, kind: "code")
      await #expect(throws: CloudFailure.unavailable) { for try await _ in snapshot.entries {} }
    } else {
      let snapshot = try await source.snapshot(projectId: nil, kind: "code")
      await #expect(throws: BackendArrivalW8Delete.Failure.incompleteCatalog) {
        try await f.coordinator.accept(entries: [], projectId: nil, complete: snapshot.scanComplete)
      }
    }
    #expect(try await f.coordinator.deleteTargets().map(\.item.id) == ["file-one"])
    #expect(await f.state.publications.isEmpty)
    #expect(await f.owner.mutations == 0)
  }

  @Test func shorterCompleteCatalogDoesNotCreateAnIntent() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    try await f.coordinator.accept(entries: [], projectId: nil, complete: true)
    #expect(await f.state.publications.isEmpty)
    #expect(await f.owner.mutations == 0)
  }

  @Test(arguments: [CloudDeleteScope.cloud, .everywhere])
  func explicitDeleteKeepsScopeActorGroupAndAnEncryptedKeeper(_ scope: CloudDeleteScope) async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let group = try await f.coordinator.delete(route: "synthetic", items: [Self.item()], scope: scope, actor: Self.actor())
    #expect(group.id == Self.group)
    let publications = await f.state.publications
    let publication = try #require(publications.first)
    #expect(publication.intent?.scope == scope.rawValue)
    #expect(publication.intent?.by == "person")
    #expect(publication.intent?.mac == Self.device)
    #expect(publication.intent?.at == Self.now - 100)
    #expect(publication.intent?.group == Self.group)
    #expect(publication.entries.first?.removed?.scope == scope.rawValue)
    #expect(publication.entries.first?.slices.isEmpty == true)
    #expect(publication.entries.first?.rawBytes == .zero)
    #expect(try await f.owner.openKeeper() == Data("Synthetic content".utf8))
    let sealed = try Data(contentsOf: f.owner.keeperFile)
    #expect(sealed.range(of: Data("Synthetic content".utf8)) == nil)
    #expect(await f.owner.deviceCopyExists == (scope == .cloud))
    #expect(await f.owner.keptUntil == Self.now + 2_592_000_000)
  }

  @Test(arguments: ["tasks", "seats", "agents"])
  func tasksAndSeatsAlwaysPublishEverywhere(_ kind: String) throws {
    let publication = try BackendArrivalW8Delete.publication([Self.entry(kind: kind)], scope: .cloud, actor: Self.actor())
    #expect(publication.intent.scope == "everywhere")
    #expect(publication.entries.first?.removed?.scope == "everywhere")
  }

  @Test func attributableAIDeleteNeedsNoSecondQuestionOrBrake() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let actor = Self.actor(by: .ai, session: "Synthetic overnight session", agent: "Synthetic agent")
    _ = try await f.coordinator.delete(route: "synthetic", items: [Self.item()], scope: .everywhere, actor: actor)
    let intent = try #require(await f.state.publications.first?.intent)
    #expect(intent.scope == "everywhere")
    #expect(intent.session == actor.session)
    #expect(intent.agent == actor.agent)
    #expect(await f.owner.mutations == 1)
  }

  @Test func explicitCloudOnlyAIInstructionPreservesDeviceCopy() throws {
    let result = try BackendArrivalW8Delete.publication([Self.entry()], scope: .cloud,
      actor: Self.actor(by: .ai, session: "Asked for Cloud only"))
    #expect(result.intent.scope == "cloud")
    #expect(result.entries.first?.removed?.by == "ai")
  }

  @Test func unattributableAIAndWrongPublishingDeviceFailBeforeWriter() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    await #expect(throws: ArrivalFailure.invalidWire) {
      _ = try await f.coordinator.delete(route: "synthetic", items: [Self.item()], scope: .everywhere,
        actor: Self.actor(by: .ai))
    }
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidAuthority) {
      _ = try await f.coordinator.delete(route: "synthetic", items: [Self.item()], scope: .everywhere,
        actor: Self.actor(device: Self.otherDevice))
    }
    #expect(await f.owner.mutations == 0)
  }

  @Test func mixedAdditionsDoNotEraseScopedRemovalCounts() throws {
    let deletion = try BackendArrivalW8Delete.publication([Self.entry()], scope: .everywhere, actor: Self.actor())
    let added = try Self.entry(id: "file-two")
    let old = try Self.generation(1, entries: [try Self.entry()])
    let new = try Self.generation(2, entries: deletion.entries + [added], intent: deletion.intent)
    let removed = try BackendArrivalW8Delete.removedEntries(deletion: new, parent: old)
    #expect(removed.map(\.recordId) == ["file-one"])
    #expect(deletion.intent.removals.first?.items.value == 1)
  }

  @Test func publicationFailureLeavesDurableOwnerIntentAndKeeper() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    await f.state.setPublishFailure(true)
    await #expect(throws: ArrivalFailure.unavailable) {
      _ = try await f.coordinator.delete(route: "synthetic", items: [Self.item()], scope: .everywhere, actor: Self.actor())
    }
    let intents = try JSONDecoder().decode([CloudDeleteIntent].self, from: Data(contentsOf: f.owner.intentFile))
    #expect(intents.map(\.group) == [Self.group])
    #expect(try await f.owner.openKeeper() == Data("Synthetic content".utf8))
    #expect(await f.state.publications.isEmpty)
  }

  @Test func missingActualWriterLeaseCannotAcknowledgeADelete() async throws {
    let f = try await Fixture.make(withWriter: false); defer { f.clean() }
    await #expect(throws: BackendArrivalW8Delete.Failure.missingWriterLease) {
      _ = try await f.coordinator.delete(route: "synthetic", items: [Self.item()], scope: .everywhere, actor: Self.actor())
    }
    #expect(await f.owner.mutations == 0)
    #expect(await f.state.publications.isEmpty)
  }

  @Test func accountSwitchWhileWaitingForActualWriterCancelsBeforeMutation() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let gate = Gate()
    await f.owner.setGate(gate)
    let work = Task { try await f.coordinator.delete(route: "synthetic", items: [Self.item()], scope: .everywhere, actor: Self.actor()) }
    await gate.waitUntilEntered()
    f.lifetime.invalidate()
    await gate.release()
    await #expect(throws: CancellationError.self) { _ = try await work.value }
    #expect(await f.owner.mutations == 0)
    #expect(await f.state.publications.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: f.owner.intentFile.path))
  }

  @Test func stopWhileWaitingForActualWriterCancelsBeforeMutation() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let gate = Gate()
    await f.owner.setGate(gate)
    let work = Task { try await f.coordinator.delete(route: "synthetic", items: [Self.item()], scope: .everywhere, actor: Self.actor()) }
    await gate.waitUntilEntered()
    await f.coordinator.stop()
    await gate.release()
    await #expect(throws: CancellationError.self) { _ = try await work.value }
    #expect(await f.owner.mutations == 0)
  }

  @Test(arguments: [CloudDeleteScope.cloud, .everywhere])
  func signedRemovalUsesReceivingOwnerWithoutReauthoringIt(_ scope: CloudDeleteScope) async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let remote = Self.actor(device: Self.otherDevice)
    let entry = try #require(BackendArrivalW8Delete.publication([Self.entry()], scope: scope, actor: remote).entries.first)
    try await f.installRemoval(entry)
    let receipt = try await f.coordinator.remove(entry)
    #expect(receipt.versionId == entry.versionId)
    #expect(await f.owner.receivedDevice == Self.otherDevice)
    #expect(await f.owner.deviceCopyExists == (scope == .cloud))
    #expect(try await f.owner.openKeeper() == Data("Synthetic content".utf8))
    #expect(await f.state.publications.isEmpty)
  }

  @Test func removalRechecksChoiceInsideActualWriterLease() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let removed = try #require(BackendArrivalW8Delete.publication([Self.entry()], scope: .everywhere, actor: Self.actor()).entries.first)
    try await f.installRemoval(removed)
    let gate = Gate()
    await f.owner.setGate(gate)
    let work = Task { try await f.coordinator.remove(removed) }
    await gate.waitUntilEntered()
    try CloudSyncChoices(off: [.codeBackup]).save(f.choices)
    await gate.release()
    await #expect(throws: ArrivalReceiveFailure.ownerBusy) { _ = try await work.value }
    #expect(await f.owner.mutations == 0)
  }

  @Test func bringBackClearsOnlyThisOwnersLocalMark() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    try await f.owner.setMark(.notOnThisMac, at: Self.now)
    let owners = try await f.coordinator.routedOwners()
    let owner = try #require(owners["synthetic"])
    _ = try await owner.bringBack([Self.item()], to: .thisMac)
    #expect(try await f.coordinator.disposition(Self.entry()) == .required)
    #expect(await f.state.changed == ["code"])
    #expect(await f.state.publications.isEmpty)
  }

  @Test func toolAndFreshModelPathsCannotObtainAnyManualBinPort() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let before = await f.state.manualCalls
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await f.coordinator.contents(allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) {
      _ = try await f.coordinator.open("file-one", version: nil, allowBin: false)
    }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) {
      _ = try await f.coordinator.retainedGroups(projectId: nil, allowBin: false)
    }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) {
      _ = try await f.coordinator.putBack(Self.group, projectId: nil, allowBin: false)
    }
    #expect(await f.state.manualCalls == before)
    #expect(await f.state.historyReads.isEmpty)
  }

  @Test @MainActor func nativeFalseAllowBinNeverEnumeratesManualRows() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let presentation = NativeArrivalWavePresentation()
    let attachment = NativeArrivalW8DeleteFactory.attachment(coordinator: f.coordinator, presentation: presentation)
    try await attachment.start()
    let before = await f.state.manualCalls
    let result = try await presentation.contents(.empty, [:], false)
    #expect(result.model.items.isEmpty)
    #expect(try await presentation.open(Self.row(), nil, false) == nil)
    #expect(await f.state.manualCalls == before)
    await attachment.stop()
  }

  @Test func liveDeleteTargetsDoNotReadOrReconstructTheBin() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let before = await f.state.manualCalls
    #expect(try await f.coordinator.deleteTargets().count == 1)
    #expect(await f.state.manualCalls == before)
    #expect(await f.owner.binReads == 0)
    #expect(await f.state.historyReads.isEmpty)
  }

  @Test func retainedBinWalksGMinusOneAndKeepsActorTime() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    try await f.installHistory()
    let groups = try await f.coordinator.retainedGroups(projectId: nil, allowBin: true)
    #expect(groups.count == 1)
    let group = try #require(groups.first)
    #expect(group.group.at == Self.now - 100)
    #expect(group.keptUntil == Self.now + 2_592_000_000)
    #expect(group.group.macName == "Fixture Mac")
    #expect(group.group.session == "Synthetic session")
    #expect(group.entries.map(\.recordId) == ["file-one"])
    #expect(await f.state.historyReads == [nil, 1])
  }

  @Test func retentionUsesServiceTimeEvenWhenActorTimeIsVeryOld() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    try await f.installHistory(actorTime: 1)
    #expect(try await f.coordinator.retainedGroups(projectId: nil, allowBin: true).count == 1)
    #expect(try BackendArrivalW8Delete.retentionEnd(Self.now) == Self.now + 2_592_000_000)
  }

  @Test func retentionBoundaryDoesNotFetchExpiredParent() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    try await f.installHistory(committedAt: Self.now - 2_592_000_000)
    #expect(try await f.coordinator.retainedGroups(projectId: nil, allowBin: true).isEmpty)
    #expect(await f.state.historyReads == [nil])
  }

  @Test func missingRetainedGenerationRefusesInsteadOfInventingEmptyBin() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    try await f.installHistory()
    await f.state.removeHistory(1)
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) {
      _ = try await f.coordinator.retainedGroups(projectId: nil, allowBin: true)
    }
  }

  @Test func tamperedHistoryAuthenticationFailsBeforeMembershipIsUsed() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    try await f.installHistory()
    await f.state.tamperHistory()
    await #expect(throws: ArrivalFailure.invalidSignature) {
      _ = try await f.coordinator.retainedGroups(projectId: nil, allowBin: true)
    }
    #expect(await f.owner.binReads == 0)
    #expect(await f.state.publications.isEmpty)
  }

  @Test func wrongParentOrForeignRemovalPartitionRefusesHistory() throws {
    let entry = try Self.entry()
    let deletion = try BackendArrivalW8Delete.publication([entry], scope: .everywhere, actor: Self.actor())
    #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) {
      _ = try BackendArrivalW8Delete.removedEntries(deletion: Self.generation(3, entries: deletion.entries, intent: deletion.intent),
        parent: Self.generation(1, entries: [entry]))
    }
    let foreign = ArrivalDeleteIntent(scope: "everywhere", by: "person", mac: Self.device, at: Self.now,
      group: Self.group, removals: [.init(kind: "code", projectId: "foreign-project", items: try .init(1))])
    #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) {
      _ = try BackendArrivalW8Delete.removedEntries(deletion: Self.generation(2, entries: deletion.entries, intent: foreign),
        parent: Self.generation(1, entries: [entry]))
    }
  }

  @Test func putBackUnionsAgainstLatestHeadAndKeepsInterveningWork() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    try await f.installHistory(withLaterAddition: true)
    _ = try await f.coordinator.putBack(Self.group, projectId: nil, allowBin: true)
    let publication = try #require(await f.state.publications.last)
    #expect(publication.intent == nil)
    #expect(Set(publication.entries.map(\.recordId)) == ["file-one", "file-two"])
    #expect(publication.entries.contains { $0.removed?.group == Self.group })
    let restored = try #require(publication.entries.first { $0.recordId == "file-one" && $0.removed == nil })
    #expect(restored.versionId == Self.version)
  }

  @Test func putBackDoesNotOverwriteNewerLiveContentOrDifferentDelete() throws {
    let original = try Self.entry()
    let newer = try Self.entry(version: "cccccccc-cccc-4ccc-8ccc-cccccccccccc", text: "Newer content")
    let restored = try BackendArrivalW8Delete.restoring([original], into: [newer], group: Self.group)
    #expect(restored == [newer])
    let laterActor = CloudDeleteActor(by: .person, mac: Self.device, macName: "Fixture Mac", at: Self.now,
      group: "dddddddd-dddd-4ddd-8ddd-dddddddddddd")
    let laterRemoval = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: laterActor).entries
    #expect(try BackendArrivalW8Delete.restoring([original], into: laterRemoval, group: Self.group) == laterRemoval)
  }

  @Test func personVersionReadAndUseGoThroughTheActualOwnerLease() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let version = BackendCloudContents.Version(id: "earlier", at: Self.now - 500, device: "Fixture Mac", bytes: 3,
      keptUntil: Self.now + 500)
    var row = Self.row(); row.versions = [version]
    #expect(try await f.coordinator.open(row.id, version: version.id, allowBin: true) == Data("Synthetic content".utf8))
    #expect(try await f.coordinator.useVersion(row, version: version, allowBin: true))
    #expect(await f.owner.usedVersions == ["earlier"])
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) {
      _ = try await f.coordinator.useVersion(row, version: version, allowBin: false)
    }
  }

  @Test func duplicateManualOwnersAndRowsRefuseAmbiguousRouting() async throws {
    let f = try await Fixture.make(duplicateManual: true); defer { f.clean() }
    await #expect(throws: BackendArrivalW8Delete.Failure.ambiguousOwner) { _ = try await f.coordinator.routedOwners() }
    await #expect(throws: BackendArrivalW8Delete.Failure.ambiguousOwner) { _ = try await f.coordinator.contents(allowBin: true) }
  }

  @Test @MainActor func stopDetachesHooksAndOldStopPreservesNewAccountBinding() async throws {
    let first = try await Fixture.make(); defer { first.clean() }
    let second = try await Fixture.make(); defer { second.clean() }
    let presentation = NativeArrivalWavePresentation()
    let old = NativeArrivalW8DeleteFactory.attachment(coordinator: first.coordinator, presentation: presentation)
    let new = NativeArrivalW8DeleteFactory.attachment(coordinator: second.coordinator, presentation: presentation)
    try await old.start()
    try await new.start()
    await old.stop()
    #expect(try await presentation.contents(.empty, [:], true).model.items.count == 1)
    await new.stop()
    #expect(try await presentation.contents(.empty, [:], true).model.items.isEmpty)
    #expect(await presentation.deleteOwners().isEmpty)
    #expect(try await presentation.deleteTargets().isEmpty)
    await #expect(throws: CancellationError.self) { _ = try await first.coordinator.contents(allowBin: true) }
  }

  @Test(arguments: ["memory", "seats", "tasks", "settings", "rules", "project-folders", "keys", "code", "app-chat", "browser"])
  func releasedSwitchMappingIsConfigurationIndependent(_ kind: String) {
    let choice = NativeArrivalW8DeleteFactory.choice(for: kind)
    if kind == "browser" { #expect(choice == nil) }
    else { #expect(choice != nil) }
  }

  @Test func retentionOverflowAndMalformedRemovalRefuseWithoutAWriter() throws {
    #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) { _ = try BackendArrivalW8Delete.retentionEnd(Int64.max) }
    #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) { _ = try BackendArrivalW8Delete.retentionEnd(0) }
    #expect(throws: BackendArrivalW8Delete.Failure.invalidAuthority) { _ = try BackendArrivalW8Delete.intent(Self.entry()) }
  }

  @Test func retainedSourceRevisionsDoNotBecomeAnAmbiguousOrShorterScan() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let earlier = try Self.entry()
    let newer = try Self.entry(version: "cccccccc-cccc-4ccc-8ccc-cccccccccccc", text: "New revision")
    try await f.coordinator.accept(entries: [earlier, newer], projectId: nil, complete: true)
    #expect(try await f.coordinator.deleteTargets().count == 1)
    #expect(await f.state.publications.isEmpty)
    let deletion = try BackendArrivalW8Delete.publication([earlier, newer], scope: .everywhere, actor: Self.actor())
    #expect(deletion.intent.removals.first?.items.value == 2)
    #expect(Set(deletion.entries.map(\.versionId)).count == 2)
  }

  @Test func putBackPreservesSignedPayloadSlicesAndUnrelatedRetainedVersions() throws {
    let plain = try Self.entry()
    let original = ArrivalEntry(kind: plain.kind, recordId: plain.recordId, projectId: plain.projectId, rootId: plain.rootId,
      versionId: plain.versionId, parents: plain.parents, originDeviceId: plain.originDeviceId, modifiedAt: plain.modifiedAt,
      storageClass: plain.storageClass, keyEpoch: plain.keyEpoch, platforms: plain.platforms, payloadType: plain.payloadType,
      payload: plain.payload, rawBytes: plain.rawBytes, rawSha256: plain.rawSha256,
      slices: [.init(bundleId: Self.group, partNumber: 1, offset: .zero, length: plain.rawBytes, sha256: plain.rawSha256)])
    let unrelated = try Self.entry(id: "file-two")
    let history = try Self.entry(id: "file-two", version: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")
    let restored = try BackendArrivalW8Delete.restoring([original], into: [unrelated, history], group: Self.group)
    #expect(restored.contains(original))
    #expect(restored.contains(unrelated))
    #expect(restored.contains(history))
    #expect(restored.first { $0.recordId == original.recordId }?.versionId == original.versionId)
    #expect(restored.first { $0.recordId == original.recordId }?.slices == original.slices)
  }

  @Test func stoppedProxyRefusesReadsAndMutationsWithoutCallingItsOldOwner() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    let proxy = try #require(try await f.coordinator.routedOwners()["synthetic"])
    await f.coordinator.stop()
    await #expect(throws: CancellationError.self) { _ = try await proxy.notHere() }
    await #expect(throws: CancellationError.self) { _ = try await proxy.binGroups() }
    await #expect(throws: CancellationError.self) {
      _ = try await proxy.deleteItems([Self.item()], scope: .everywhere, by: Self.actor())
    }
    #expect(await f.owner.mutations == 0)
    #expect(await f.owner.binReads == 0)
  }

  @Test func nonthrowingOwnerHookStillReportsFailureInsteadOfAnEmptyBin() async throws {
    let owner = BackendArrivalW8Delete.UnavailableOwner()
    #expect(throws: BackendArrivalW8Delete.Failure.unavailable) { _ = try owner.notHere() }
    #expect(throws: BackendArrivalW8Delete.Failure.unavailable) { _ = try owner.binGroups() }
    #expect(!owner.canDeleteEverywhere())
  }

  @Test func lifecycleReplayUsesDurableExplicitActionAndAcknowledgesOnlyAcceptance() async throws {
    let f = try await Fixture.make(); defer { f.clean() }
    await f.state.setPublishFailure(true)
    await #expect(throws: ArrivalFailure.unavailable) {
      _ = try await f.coordinator.delete(route: "synthetic", items: [Self.item()], scope: .everywhere, actor: Self.actor())
    }
    #expect(FileManager.default.fileExists(atPath: f.owner.pendingFile.path))
    await f.state.setPublishFailure(false)
    try await f.coordinator.flushPending()
    #expect(await f.state.publications.count == 1)
    #expect(!FileManager.default.fileExists(atPath: f.owner.pendingFile.path))
    #expect(await f.owner.keptUntil == Self.now + 2_592_000_000)
    try await f.coordinator.flushPending()
    #expect(await f.state.publications.count == 1)
  }

  private static func actor(by: CloudDeleteBy = .person, session: String? = nil, agent: String? = nil,
    device: String = ArrivalW8DeleteTests.device) -> CloudDeleteActor {
    .init(by: by, mac: device, macName: "Fixture Mac", session: session, agent: agent, at: now - 100, group: group)
  }
  private static func entry(id: String = "file-one", kind: String = "code", version: String = ArrivalW8DeleteTests.version,
    text: String = "Synthetic content") throws -> ArrivalEntry {
    let payload = CloudValue(.object([.init("text", .string(text))]))
    let bytes = try CloudWire.canonical(payload)
    return .init(kind: kind, recordId: id, projectId: nil, rootId: nil, versionId: version, parents: [],
      originDeviceId: device, modifiedAt: now - 500, storageClass: .brain, keyEpoch: 1, platforms: [.macos],
      payloadType: "synthetic-owned-record", payload: payload, rawBytes: try .init(Int64(bytes.count)),
      rawSha256: CloudSyncBytes.hash(bytes), slices: [])
  }
  private static func item(id: String = "file-one") -> CloudDeleteItem {
    .init(id: id, kind: "synthetic", name: "Fixture file", place: id)
  }
  private static func row() -> BackendCloudContents.Item {
    var row = BackendCloudContents.Item(id: "file-one", kind: .other, name: "Fixture file", place: nil,
      changedBy: "Fixture Mac", changedAt: now, presence: [], onDevices: [], history: [], bytes: 17,
      entries: nil, note: nil, isText: true)
    row.deleteItems = [item()]; row.canRemove = true; row.canOpen = true
    return row
  }
  private static func generation(_ number: Int64, entries: [ArrivalEntry], intent: ArrivalDeleteIntent? = nil,
    committedAt: Int64 = ArrivalW8DeleteTests.now) throws -> BackendArrivalW8Delete.Generation {
    BackendArrivalW8Delete.Generation(number: try ArrivalCounter(number), projectId: nil,
      committedAt: committedAt, intent: intent, entries: entries)
  }
  private static func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-w8-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  private struct Publication: Sendable {
    let entries: [ArrivalEntry]
    let intent: ArrivalDeleteIntent?
  }
  private actor State {
    var manualCalls = 0
    var publications: [Publication] = []
    var changed: [String] = []
    var historyReads: [Int64?] = []
    var history: [Int64: ArrivalB9Fixtures.Verified] = [:]
    var head: Int64 = 0
    var publishFailure = false
    var tampered = false
    func noteManual() { manualCalls += 1 }
    func sourceChanged(_ kind: String) { changed.append(kind) }
    func setPublishFailure(_ value: Bool) { publishFailure = value }
    func tamperHistory() { tampered = true }
    func removeHistory(_ number: Int64) { history[number] = nil }
    func save(_ generation: BackendArrivalW8Delete.Generation) async throws {
      history[generation.number.value] = try await ArrivalB9Fixtures.verified(generation.entries,
        intent: generation.intent, committedAt: generation.committedAt,
        generation: generation.number.value, deviceId: generation.intent?.mac ?? ArrivalW8DeleteTests.device,
        requestId: UUID().uuidString.lowercased())
      head = max(head, generation.number.value)
    }
    func capability(_ number: Int64) throws -> ArrivalB9Fixtures.Verified {
      try #require(history[number])
    }
    func read(_ project: String?, _ generation: ArrivalCounter?) async throws -> BackendArrivalW8Delete.Generation {
      historyReads.append(generation?.value)
      guard project == nil, let saved = history[generation?.value ?? head] else { throw BackendArrivalW8Delete.Failure.invalidHistory }
      let answer: ArrivalIndexAnswer
      let corruptSignature = tampered
      if corruptSignature {
        let raw = try NativeRPCValue.parseJSON(CloudArrivalWire.encode(saved.answer))
          .setting("signature", .string(CloudSecretsCrypto.encode(Data(repeating: 0, count: 64))))
        answer = try CloudArrivalWire.decode(ArrivalIndexAnswer.self, from: raw.encodedJSON())
      } else { answer = saved.answer }
      let verified: ArrivalVerifiedIndex
      do { verified = try await saved.receiver.readIndex(answer, projectId: nil) }
      catch CloudFailure.checksumMismatch where corruptSignature {
        // Preserve this history port's original error after the real signature check rejects it.
        throw ArrivalFailure.invalidSignature
      }
      return try .init(answer: answer, verified: verified)
    }
    func publish(_ entries: [ArrivalEntry], _ intent: ArrivalDeleteIntent?) async throws -> ArrivalIndexPublished {
      guard !publishFailure else { throw ArrivalFailure.unavailable }
      publications.append(.init(entries: entries, intent: intent))
      let number = head + 1
      try await save(ArrivalW8DeleteTests.generation(number, entries: entries, intent: intent))
      let answer = try capability(number).answer
      let receipt = ArrivalIndexPublished(requestId: answer.requestId, generation: answer.generation,
        parentGeneration: try .init(number - 1), descriptorHash: answer.descriptorHash, inventory: answer.inventory,
        sequence: try .init(number), committedAt: ArrivalW8DeleteTests.now)
      let request = ArrivalPublishIndexRequest(requestId: answer.requestId, scope: "account", projectId: nil,
        parentGeneration: try .init(number - 1), descriptorHash: answer.descriptorHash, indexBundleIds: answer.indexBundleIds,
        inventory: answer.inventory, signature: answer.signature, members: answer.members, deleteIntent: intent)
      accepted[answer.requestId] = .init(pending: .init(subject: ArrivalB9Fixtures.subject, observationHash: String(repeating: "0", count: 64),
        request: request, recipients: BackendArrivalCatalogPublisher.intendedRecipients), receipt: receipt)
      return receipt
    }
    /// The common publisher's receipts (needed for every delete since 26 Nov), kept in memory here.
    private var accepted: [String: BackendArrivalCatalogPublisher.Accepted] = [:]
    func accepted(_ requestId: String) -> BackendArrivalCatalogPublisher.Accepted? { accepted[requestId] }
    func accepted(for recipient: BackendArrivalCatalogPublisher.Recipient) -> BackendArrivalCatalogPublisher.Accepted? {
      accepted.values.first { $0.pending.recipients.contains(recipient) }
    }
    nonisolated func publisher() throws -> BackendArrivalCatalogPublisher {
      var journal = BackendArrivalCatalogPublisher.Journal(load: { nil }, save: { _ in }, clear: { _ in })
      journal.accepted = { await self.accepted($0) }
      journal.findAccepted = { await self.accepted(for: $0) }
      journal.acknowledge = { _, _ in }
      return try .init(subject: ArrivalB9Fixtures.subject, deviceId: ArrivalW8DeleteTests.device, expectedKinds: [],
        ports: .init(current: { true }, read: { nil }, exhaustive: { true }, seal: { _, _, _, _ in throw ArrivalFailure.unavailable },
          sign: { _ in throw ArrivalFailure.unavailable }, publish: { _ in throw ArrivalFailure.unavailable }), journal: journal)
    }
  }

  private actor Gate {
    private var entered = false
    private var released = false
    private var arrival: [CheckedContinuation<Void, Never>] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func enter() async {
      entered = true
      arrival.forEach { $0.resume() }; arrival.removeAll()
      if !released { await withCheckedContinuation { waiting.append($0) } }
    }
    /// fix9 join: bounded (30 s). A delete refused before its writer (26 Nov: no publication receipts) fails, never hangs.
    @discardableResult func waitUntilEntered() async -> Bool {
      let deadline = Date().addingTimeInterval(30)
      while !entered, Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
      if !entered { Issue.record("the delete never reached its writer") }
      return entered
    }
    func release() { released = true; waiting.forEach { $0.resume() }; waiting.removeAll() }
  }

  private actor SyntheticOwner: BackendArrivalW8DeleteWriter, BackendArrivalW8DeleteRouting {
    nonisolated let folder: URL
    nonisolated var keeperFile: URL { folder.appendingPathComponent("keeper.sealed") }
    nonisolated var intentFile: URL { folder.appendingPathComponent("intents.json") }
    nonisolated var pendingFile: URL { folder.appendingPathComponent("pending.json") }
    nonisolated var marksFile: URL { folder.appendingPathComponent("marks.json") }
    nonisolated let choices: URL
    private let keeperKey = SymmetricKey(size: .bits256)
    var markReads = 0
    var mutations = 0
    var binReads = 0
    var deviceCopyExists = true
    var receivedDevice: String?
    var usedVersions: [String] = []
    var keptUntil: Int64?
    var gate: Gate?
    init(root: URL, account: String, device: String) {
      folder = root.appendingPathComponent(account + "/" + device, isDirectory: true)
      choices = root.appendingPathComponent("sync-choices.json")
    }
    func setGate(_ gate: Gate) { self.gate = gate }
    func marks() throws -> [String: CloudDeleteMark] {
      guard FileManager.default.fileExists(atPath: marksFile.path) else { return [:] }
      return try JSONDecoder().decode([String: CloudDeleteMark].self, from: Data(contentsOf: marksFile))
    }
    func setMark(_ mark: CloudLocalMark, at: Int64) throws {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try JSONEncoder().encode(["file-one": CloudDeleteMark(place: "file-one", mark: mark, at: at)]).write(to: marksFile, options: .atomic)
    }
    func arrivalW8Item(_ entry: ArrivalEntry) -> CloudDeleteItem? { Self.itemFor(entry) }
    private static func itemFor(_ entry: ArrivalEntry) -> CloudDeleteItem? {
      entry.kind == "code" ? .init(id: entry.recordId, kind: "synthetic", name: "Fixture file", place: entry.recordId) : nil
    }
    func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) throws -> CloudDeleteMark? {
      try lease.withMutation { markReads += 1; return try marks()[entry.recordId] }
    }
    func openKeeper() throws -> Data {
      try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: keeperFile)), using: keeperKey)
    }
    func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
      lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
      if let gate { await gate.enter() }
      // This is the actual synthetic writer transaction, after the deliberate suspension.
      return try lease.withMutation {
        if case .removeVerified(let entry, let intent, let generation, let committedAt) = action {
          guard generation.value > 0, committedAt > 0,
            try BackendArrivalW8Delete.intent(entry) == intent else { throw BackendArrivalW8Delete.Failure.invalidHistory }
          keptUntil = try BackendArrivalW8Delete.retentionEnd(committedAt)
        }
        switch action {
        case .catalog(let entries):
          for entry in entries { try entry.validate() }
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
          try JSONEncoder().encode(entries).write(to: folder.appendingPathComponent("catalog.json"), options: .atomic)
          return .done
        case .recordPublication(let action, let receipt):
          try action.validate()
          let saved = try JSONDecoder().decode([BackendArrivalW8Delete.PendingPublication].self, from: Data(contentsOf: pendingFile))
          guard saved.contains(action) else { throw BackendArrivalW8Delete.Failure.changed }
          let recorded = saved.map { pending in
            pending == action ? BackendArrivalW8Delete.PendingPublication(entries: pending.entries, intent: pending.intent,
              publicationReceipt: receipt) : pending
          }
          try JSONEncoder().encode(recorded).write(to: pendingFile, options: .atomic)
          return .done
        case .delete(let items, let expected, let scope, let actor):
          guard expected.allSatisfy({ $0.removed == nil }) else { throw BackendArrivalW8Delete.Failure.changed }
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
          let bytes = try #require(AES.GCM.seal(Data("Synthetic content".utf8), using: keeperKey).combined)
          try bytes.write(to: keeperFile, options: .atomic)
          _ = try openKeeper()
          try JSONEncoder().encode(items.map { actor.intent(place: $0.id, scope: scope) }).write(to: intentFile, options: .atomic)
          let publication = try BackendArrivalW8Delete.publication(expected, scope: scope, actor: actor)
          try JSONEncoder().encode([BackendArrivalW8Delete.PendingPublication(entries: publication.entries, intent: publication.intent)])
            .write(to: pendingFile, options: .atomic)
          if scope == .cloud { try setMark(.onlyOnThisMac, at: actor.at) }
          else { deviceCopyExists = false }
          mutations += 1
          return .group(.init(id: actor.group, by: actor.by, macName: actor.macName, session: actor.session,
            agent: actor.agent, at: actor.at, items: items))
        case .remove(let entry, let intent), .removeVerified(let entry, let intent, _, _):
          guard CloudSyncChoices.load(choices).isOn(.codeBackup), try marks()[entry.recordId] == nil else {
            throw ArrivalReceiveFailure.ownerBusy
          }
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
          let sealed = try #require(AES.GCM.seal(Data("Synthetic content".utf8), using: keeperKey).combined)
          try sealed.write(to: keeperFile, options: .atomic)
          _ = try openKeeper()
          if intent.scope == .cloud { try setMark(.onlyOnThisMac, at: intent.at) }
          else { deviceCopyExists = false }
          receivedDevice = intent.mac
          mutations += 1
          return .receipt(.init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256,
            normalizedSha256: entry.normalizedSha256))
        case .bringBack(let items, _):
          var saved = try marks()
          for item in items { saved[item.id] = nil }
          try JSONEncoder().encode(saved).write(to: marksFile, options: .atomic)
          mutations += 1
          return .items(items)
        case .putBack: mutations += 1; return .items([])
        case .restore(let entries, let expected, let group):
          guard entries.allSatisfy({ entry in expected.filter { $0.recordId == entry.recordId }.allSatisfy { $0.removed?.group == group } }) else {
            throw BackendArrivalW8Delete.Failure.changed
          }
          mutations += 1
          return .entries(entries)
        case .purge: mutations += 1; return .done
        case .useVersion(_, let version): usedVersions.append(version); mutations += 1; return .done
        case .notHere: return .marks(try notHere())
        case .binGroups: binReads += 1; return .groups([])
        case .pending:
          guard FileManager.default.fileExists(atPath: pendingFile.path) else { return .pending([]) }
          return .pending(try JSONDecoder().decode([BackendArrivalW8Delete.PendingPublication].self, from: Data(contentsOf: pendingFile)))
        case .published(let action, let receipt):
          try action.validate()
          keptUntil = try BackendArrivalW8Delete.retentionEnd(receipt.committedAt)
          if FileManager.default.fileExists(atPath: pendingFile.path) { try FileManager.default.removeItem(at: pendingFile) }
          return .done
        }
      }
    }
    // These legacy mutation methods are traps: Arrival must use the actual lease capability above.
    func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by: CloudDeleteActor) throws -> CloudBinGroup {
      throw BackendArrivalW8Delete.Failure.missingWriterLease
    }
    func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) throws -> [CloudDeleteItem] {
      throw BackendArrivalW8Delete.Failure.missingWriterLease
    }
    func notHere() throws -> [CloudNotHereItem] {
      try marks().values.map { .init(item: ArrivalW8DeleteTests.item(id: $0.place), mark: $0.mark, at: $0.at) }
    }
    func binGroups() -> [CloudBinGroup] { binReads += 1; return [] }
    func putBackGroup(_ group: String) throws -> [CloudDeleteItem] { throw BackendArrivalW8Delete.Failure.missingWriterLease }
    func deleteForGood(_ items: [CloudDeleteItem]) throws { throw BackendArrivalW8Delete.Failure.missingWriterLease }
  }

  private struct ReadOnlyOwner: CloudDeleteOwning {
    func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by: CloudDeleteActor) throws -> CloudBinGroup { throw CloudFailure.unavailable }
    func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) throws -> [CloudDeleteItem] { throw CloudFailure.unavailable }
    func notHere() -> [CloudNotHereItem] { [] }
    func binGroups() -> [CloudBinGroup] { [] }
    func putBackGroup(_ group: String) throws -> [CloudDeleteItem] { throw CloudFailure.unavailable }
    func deleteForGood(_ items: [CloudDeleteItem]) throws { throw CloudFailure.unavailable }
  }
  private struct FailedSource: ArrivalSourcePort {
    let throwDuringRead: Bool
    func snapshot(projectId: String?, kind: String) -> ArrivalSourceSnapshot {
      .init(scanComplete: throwDuringRead, entries: AsyncThrowingStream { continuation in
        if throwDuringRead { continuation.finish(throwing: CloudFailure.unavailable) }
        else { continuation.finish() }
      })
    }
    func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) throws -> Data { throw CloudFailure.unavailable }
  }

  private struct Fixture: Sendable {
    let root: URL
    let owner: SyntheticOwner
    let state: State
    let coordinator: BackendArrivalW8Delete
    let lifetime: CloudArrivalWriteLifetime
    var choices: URL { root.appendingPathComponent("sync-choices.json") }
    static func make(withWriter: Bool = true, duplicateManual: Bool = false) async throws -> Self {
      let root = try ArrivalW8DeleteTests.scratch(), state = State(), lifetime = CloudArrivalWriteLifetime()
      let owner = SyntheticOwner(root: root, account: "account-a", device: ArrivalW8DeleteTests.device)
      try await state.save(ArrivalW8DeleteTests.generation(1, entries: [ArrivalW8DeleteTests.entry()]))
      let manual = BackendArrivalComposition.ManualAccess(owners: {
        await state.noteManual()
        let value: any CloudDeleteOwning
        if withWriter { value = owner } else { value = ReadOnlyOwner() }
        return ["synthetic": value]
      }, contents: { await state.noteManual(); return [ArrivalW8DeleteTests.row()] },
        open: { _, _ in await state.noteManual(); return Data("Synthetic content".utf8) },
        useVersion: { _, _ in throw BackendArrivalW8Delete.Failure.missingWriterLease })
      let choices = root.appendingPathComponent("sync-choices.json")
      let coordinator = BackendArrivalW8Delete(subject: ArrivalB9Fixtures.subject, deviceId: ArrivalW8DeleteTests.device, lifetime: lifetime,
        ports: try .init(check: { try lifetime.check() },
          syncEnabled: { _ in CloudSyncChoices.load(choices).isOn(.codeBackup) },
          mark: { try await owner.arrivalW8Mark($0, lease: $1) },
          target: { entry in .init(item: ArrivalW8DeleteTests.item(id: entry.recordId)) },
          owners: { [:] }, manuals: { duplicateManual ? [manual, manual] : [manual] },
          history: { try await state.read($0, $1) }, publish: { try await state.publish($0, $1) },
          sourceChanged: { await state.sourceChanged($0) }, macName: { _ in "Fixture Mac" }, now: { ArrivalW8DeleteTests.now })
          .withPublicationAcknowledgements(state.publisher()))
      try await coordinator.accept(entries: [ArrivalW8DeleteTests.entry()], projectId: nil, complete: true)
      if !duplicateManual { try await coordinator.start() }
      return .init(root: root, owner: owner, state: state, coordinator: coordinator, lifetime: lifetime)
    }
    func clean() { try? FileManager.default.removeItem(at: root) }
    func installRemoval(_ entry: ArrivalEntry) async throws {
      let intent = try BackendArrivalW8Delete.intent(entry)
      let pending = try BackendArrivalB9KeeperTransactions.pending(entries: [entry], intent: intent)
      try await state.save(ArrivalW8DeleteTests.generation(2, entries: [entry], intent: pending.intent))
      let proof = try await state.capability(2)
      try await coordinator.catalog(proof.index, publication: proof.answer)
    }
    func installHistory(actorTime: Int64 = ArrivalW8DeleteTests.now - 100,
      committedAt: Int64 = ArrivalW8DeleteTests.now, withLaterAddition: Bool = false) async throws {
      let original = try ArrivalW8DeleteTests.entry()
      let actor = CloudDeleteActor(by: .ai, mac: ArrivalW8DeleteTests.device, macName: "Fixture Mac",
        session: "Synthetic session", agent: "Synthetic agent", at: actorTime, group: ArrivalW8DeleteTests.group)
      let deletion = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: actor)
      try await state.save(ArrivalW8DeleteTests.generation(1, entries: [original], committedAt: committedAt - 1))
      try await state.save(ArrivalW8DeleteTests.generation(2, entries: deletion.entries, intent: deletion.intent, committedAt: committedAt))
      if withLaterAddition {
        try await state.save(ArrivalW8DeleteTests.generation(3, entries: deletion.entries + [ArrivalW8DeleteTests.entry(id: "file-two")],
          committedAt: committedAt + 1))
      }
    }
  }

  private struct NoHTTP: BackendCloudAccountHTTP, ArrivalHTTPPort {
    func send(_ request: BackendCloudAccountRequest) throws -> BackendCloudAccountResponse { throw CloudFailure.unavailable }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> ArrivalHTTPResponse { throw CloudFailure.unavailable }
  }
  private static func noOwnersContext(root: URL, enabled: Bool) async throws -> NativeArrivalWaveContext {
    let base = try #require(URL(string: "https://w8.test/v1")), issuer = "https://issuer.test/auth/v1"
    let configuration = try CloudAccountConfiguration(baseURL: base, issuer: issuer,
      websiteStartURL: #require(URL(string: "https://w8.test/start")), storeAuthURL: #require(URL(string: issuer)),
      publishableKey: "synthetic-public", deviceLabel: "Fixture Mac", appVersion: "fixture", environment: .fixture)
    let identity = BackendCloudAccountIdentity(configuration: configuration,
      store: .init(read: { nil }, write: { _ in }, remove: {}), http: NoHTTP())
    let now = Int64(Date().timeIntervalSince1970)
    let claims = CloudValue(.object([.init("iss", .string(issuer)), .init("sub", .string(otherDevice)),
      .init("role", .string("authenticated")), .init("aud", .string("authenticated")),
      .init("iat", .number(Double(now))), .init("exp", .number(Double(now + 3600))), .init("session_id", .string(group))]))
    try await identity.install(.init(accessToken: "synthetic." + BackendCloudAccountIdentity.base64(CloudWire.canonical(claims)) + ".synthetic",
      refreshToken: "synthetic-refresh", expiresAt: (now + 3600) * 1000, user: .init(id: otherDevice, displayName: "Fixture"), capabilities: .closed))
    let registration = try await identity.deviceRegistration()
    let capabilities = ArrivalCapabilities(requestId: group, protocolName: CloudArrivalWire.protocolName, enabled: enabled,
      storageEntitled: true, formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat], maxPartBytes: try .init(67_108_864),
      maxParts: 10_000, transfersPerDevice: 8, transfersPerAccount: 32, openUploadsPerDevice: 16, controlBodyBytes: 4_194_304,
      storageLimitBytes: try .init(1_000_000), storedBytes: .zero, reservedBytes: .zero,
      unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
    let subject = CloudSubject(issuer: issuer, sub: otherDevice)
    let endpoint = try CloudSyncEndpoint(base: base, environment: .test, objectHosts: ["w8.test"])
    let transport = try CloudArrivalTransport(endpoint: endpoint, subject: subject, auth: identity, http: NoHTTP())
    let local = BackendCloudSecretsProtectedStore(subject: subject, deviceId: registration.deviceId,
      read: { nil }, write: { _ in }, archiveRead: { _ in nil })
    let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: registration,
      sessionId: group, capabilities: capabilities, transport: transport, brain: { _ in Data(repeating: 1, count: 32) },
      local: local, approved: { false })
    let records = BackendArrivalComposition.Records(resolve: { _, _ in throw CloudFailure.unavailable }, current: { true },
      keyEpoch: { 1 }, disposition: { _ in .required })
    let engine = try BackendArrivalComposition.Engine(subject: otherDevice, directory: root, transport: transport, unlock: unlock, records: records)
    let shared = BackendArrivalComposition.AttachmentContext(subject: otherDevice, device: registration, directory: root,
      capabilities: capabilities, transport: transport, engine: engine, lifetime: .init(), current: { true })
    return .init(shared: shared, identity: identity, configuration: configuration, dataRoot: root, recordOwners: nil,
      secretOwners: nil, owners: nil)
  }
}

private extension BackendCloudContents {
  static var empty: Self { .init(devices: [], counts: [:], items: [], activity: []) }
}
