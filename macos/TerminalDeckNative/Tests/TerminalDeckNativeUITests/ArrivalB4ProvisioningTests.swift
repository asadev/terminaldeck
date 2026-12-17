import Darwin
import CryptoKit
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

@Suite("ArrivalB4ProvisioningTests", .serialized)
final class ArrivalB4ProvisioningTests: @unchecked Sendable {
  @Test func discoversBothConventionalAndConfiguredRoots() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let roots = try BackendArrivalProvisioning.conventionalRoots() + [f.custom]
    for (offset, root) in roots.enumerated() {
      let file = try PortablePath(anchor: root.anchor, segments: root.segments + ["\(offset).mobileprovision"])
      try Data([UInt8(offset)]).write(to: URL(fileURLWithPath: f.paths.project(file)))
    }
    let discovery = try await f.owner.discoverProvisioning()
    #expect(discovery.files.count == 3)
    #expect(discovery.waiting.isEmpty)
  }

  @Test func configuredRootDiscoveryIncludesNestedProfiles() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let nested = try PortablePath(anchor: .home, segments: f.custom.segments + ["nested", "a.provisionprofile"])
    let path = try f.paths.project(nested)
    try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([0x30, 0]).write(to: URL(fileURLWithPath: path))
    let discovery = try await f.owner.discoverProvisioning()
    #expect(discovery.files.contains(nested))
  }

  @Test func missingConfiguredRootIsUnavailableAndPreservesKnownRecord() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    try FileManager.default.removeItem(atPath: f.paths.project(f.custom))
    let record = try f.profile()
    let snapshot = await BackendArrivalProvisioning.capture(known: [record], keyEpoch: 1,
      ports: await f.owner.provisioningPorts().capture)
    #expect(snapshot.records.contains(record))
    #expect(!snapshot.complete)
  }

  @Test func discoveryRejectsSymlinkedProfilesBeforeOpeningBytes() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let root = try f.paths.project(f.custom)
    try FileManager.default.createSymbolicLink(atPath: root + "/bad.mobileprovision", withDestinationPath: f.outside.path)
    let discovery = try await f.owner.discoverProvisioning()
    #expect(discovery.files.isEmpty)
    #expect(!discovery.waiting.isEmpty)
  }

  @Test(arguments: ["signed.mobileprovision", "signed.provisionprofile"])
  func preservesExactSignedBytesWithoutCMSOrPlistRewrite(name: String) async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let bytes = Data([0x30, 0x80, 0xa0, 0xff, 0x00, 0x0d, 0x0a, 0x01])
    let record = try f.profile(bytes: bytes, name: name)
    let placed = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    #expect(placed.first?.outcome == .applied)
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.paths.project(record.key.location.file))) == bytes)
    #expect(f.native.events.isEmpty)
  }

  @Test func replayReusesOriginalIdentityAndRawReference() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    let ports = await f.owner.provisioningPorts()
    _ = await BackendArrivalProvisioning.place([record], ports: ports.place)
    let snapshot = await BackendArrivalProvisioning.capture(known: [record], keyEpoch: 1, ports: ports.capture)
    let replay = try #require(snapshot.records.first)
    #expect(replay.key.identity == record.key.identity)
    #expect(replay.key.sealed == record.key.sealed)
    #expect(replay.key.identity.parents == [ArrivalB4Fixture.parent])
    #expect(replay.key.identity.originDeviceId == ArrivalB4Fixture.device)
    #expect(replay.key.identity.modifiedAt == 100)
  }

  @Test func repeatedPlacementVerifiesAlreadyPresentExactBytes() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    let ports = await f.owner.provisioningPorts()
    _ = await BackendArrivalProvisioning.place([record], ports: ports.place)
    let second = await BackendArrivalProvisioning.place([record], ports: ports.place)
    #expect(second.first?.outcome == .alreadyPresent)
  }

  @Test func bulkCaptureBoundaryPreservesKnownProfileWithoutSmallReaderFallback() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    let url = URL(fileURLWithPath: try f.paths.project(record.key.location.file))
    try Data().write(to: url)
    let file = try FileHandle(forWritingTo: url)
    try file.truncate(atOffset: 9 * 1024 * 1024)
    try file.close()
    let snapshot = await BackendArrivalProvisioning.capture(known: [record], keyEpoch: 1,
      ports: await f.owner.provisioningPorts().capture)
    #expect(!snapshot.complete)
    #expect(snapshot.records.contains(record))
  }

  @Test func unknownLocalBytesRemainAndIncomingBytesAreRetained() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    let path = try f.paths.project(record.key.location.file)
    let local = Data("different synthetic signed bytes".utf8)
    try local.write(to: URL(fileURLWithPath: path))
    let placed = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    #expect(placed.first?.outcome == .waiting)
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == local)
    let manual = try await f.owner.manualAccess()
    let retained = try await manual.open(record.key.identity.recordId, record.key.identity.versionId)
    #expect(try retained == f.memory.open(record.key.sealed))
  }

  @Test func replacesKnownAncestorOnlyAfterRetainingItsExactOriginal() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let old = try f.profile(bytes: Data([1, 2, 3]))
    let newer = try f.profile(bytes: Data([9, 8, 7]), version: "30000000-0000-4000-8000-000000000002",
      parents: [old.key.identity.versionId], modifiedAt: 90)
    let ports = await f.owner.provisioningPorts()
    _ = await BackendArrivalProvisioning.place([old], ports: ports.place)
    let placed = await BackendArrivalProvisioning.place([newer], ports: ports.place)
    #expect(placed.first?.outcome == .applied)
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.paths.project(newer.key.location.file))) == Data([9, 8, 7]))
    let manual = try await f.owner.manualAccess()
    #expect(try await manual.open(old.key.identity.recordId, old.key.identity.versionId) == Data([1, 2, 3]))
  }

  @Test func olderChildCannotClobberKnownDescendant() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let old = try f.profile(bytes: Data([1]))
    let newer = try f.profile(bytes: Data([2]), version: "30000000-0000-4000-8000-000000000002",
      parents: [old.key.identity.versionId], modifiedAt: 90)
    let ports = await f.owner.provisioningPorts()
    _ = await BackendArrivalProvisioning.place([newer], ports: ports.place)
    let placed = await BackendArrivalProvisioning.place([old], ports: ports.place)
    #expect(placed.first?.outcome == .waiting)
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.paths.project(newer.key.location.file))) == Data([2]))
  }

  @Test func profileFileAndParentModesArePrivate() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    _ = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    let path = try f.paths.project(record.key.location.file)
    var info = stat()
    #expect(lstat(path, &info) == 0)
    #expect(info.st_mode & 0o777 == 0o600)
    #expect(info.st_nlink == 1)
    #expect(lstat(URL(fileURLWithPath: path).deletingLastPathComponent().path, &info) == 0)
    #expect(info.st_mode & 0o777 == 0o700)
  }

  @Test func symlinkDestinationNeverChangesOutsideMaterial() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    let outside = f.outside.appendingPathComponent("untouched")
    try Data([5]).write(to: outside)
    try FileManager.default.createSymbolicLink(atPath: f.paths.project(record.key.location.file), withDestinationPath: outside.path)
    let placed = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    #expect(placed.first?.outcome == .waiting)
    #expect(try Data(contentsOf: outside) == Data([5]))
  }

  @Test func hardlinkDestinationIsNotAcceptedAsPrivatePlacement() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    let outside = f.outside.appendingPathComponent("untouched")
    try f.memory.open(record.key.sealed).write(to: outside)
    #expect(link(outside.path, try f.paths.project(record.key.location.file)) == 0)
    let placed = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    #expect(placed.first?.outcome == .waiting)
  }

  @Test func wrongRawHashRefusesCommitBeforeWriting() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    try await f.custody.retain(.provisioning(record))
    await #expect(throws: BackendNativeSigningOwner.Failure.verification) {
      try await f.owner.commitProfile(record, bytes: Data([0]), destination: f.paths.project(record.key.location.file))
    }
    #expect(!FileManager.default.fileExists(atPath: try f.paths.project(record.key.location.file)))
  }

  @Test func wrongDestinationCannotEscapePortableProjection() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    await #expect(throws: BackendNativeSigningOwner.Failure.verification) {
      try await f.owner.commitProfile(record, bytes: f.memory.open(record.key.sealed), destination: f.outside.appendingPathComponent("wrong").path)
    }
  }

  @Test func disabledKindSuppressesBeforeCreatingSigningReservation() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    f.memory.enabled = false
    let placed = await BackendArrivalProvisioning.place([try f.profile()], ports: await f.owner.provisioningPorts().place)
    #expect(placed.first?.outcome == .suppressed)
    #expect(!FileManager.default.fileExists(atPath: try f.paths.project(BackendArrivalSigning.managedKeychain()).replacingOccurrences(of: "arrival-signing.keychain-db", with: ".writer-lock")))
  }

  @Test func accountRetirementInsideWriterPreventsProfileCommit() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    f.memory.invalidateBeforeWrite = true
    let placed = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    #expect(placed.first?.outcome == .waiting)
    #expect(!FileManager.default.fileExists(atPath: try f.paths.project(record.key.location.file)))
  }

  @Test func sameVersionWithChangedOriginalMetadataIsRefused() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let first = try f.profile()
    try await f.custody.retain(.provisioning(first))
    let changed = try f.profile(modifiedAt: 999)
    await #expect(throws: BackendNativeSigningOwner.Failure.changed) { try await f.custody.retain(.provisioning(changed)) }
  }

  @Test func personManualOpenReadsExactRetainedVersion() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    try await f.custody.retain(.provisioning(record))
    let manual = try await f.owner.manualAccess()
    #expect(try await manual.open(record.key.identity.recordId, record.key.identity.versionId) == f.memory.open(record.key.sealed))
    let owners = try await manual.owners()
    #expect(owners["arrival-native-signing"] is BackendArrivalB4SigningCustody)
  }

  @Test func ordinaryMissingFileDoesNotCreateDeletePublication() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    try await f.custody.retain(.provisioning(record))
    let lease = BackendArrivalW8Delete.Lease(account: f.account, attachment: f.attachment)
    let answer = try await f.custody.arrivalW8Perform(.pending, lease: lease)
    guard case .pending(let values) = answer else { Issue.record("Expected pending publication answer"); return }
    #expect(values.isEmpty)
  }

  @Test func handDeletionPersistsLocalMarkAndDoesNotRestoreAutomatically() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    let ports = await f.owner.provisioningPorts()
    _ = await BackendArrivalProvisioning.place([record], ports: ports.place)
    let path = try f.paths.project(record.key.location.file)
    try FileManager.default.removeItem(atPath: path)
    let retry = await BackendArrivalProvisioning.place([record], ports: ports.place)
    #expect(retry.first?.outcome == .suppressed)
    #expect(!FileManager.default.fileExists(atPath: path))
    let restarted = BackendArrivalB4SigningCustody(environment: f.environment)
    let state = try await restarted.disposition(.provisioning(record))
    #expect(state == .notOnThisDevice)
    let lease = BackendArrivalW8Delete.Lease(account: f.account, attachment: f.attachment)
    guard case .pending(let pending) = try await f.custody.arrivalW8Perform(.pending, lease: lease) else { Issue.record("Expected pending answer"); return }
    #expect(pending.isEmpty)
  }

  @Test func newerRemoteVersionCannotUndoHandDeletionMark() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    let ports = await f.owner.provisioningPorts()
    _ = await BackendArrivalProvisioning.place([record], ports: ports.place)
    try FileManager.default.removeItem(atPath: f.paths.project(record.key.location.file))
    let newer = try f.profile(bytes: Data([9]), version: "30000000-0000-4000-8000-000000000002",
      parents: [record.key.identity.versionId], modifiedAt: 999)
    let retry = await BackendArrivalProvisioning.place([newer], ports: ports.place)
    #expect(retry.first?.outcome == .suppressed)
    #expect(!FileManager.default.fileExists(atPath: try f.paths.project(record.key.location.file)))
  }

  @Test func disappearedWholeRootIsUnavailableInsteadOfEmptyOrRecreated() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    let ports = await f.owner.provisioningPorts()
    _ = await BackendArrivalProvisioning.place([record], ports: ports.place)
    let directory = URL(fileURLWithPath: try f.paths.project(record.key.location.file)).deletingLastPathComponent()
    try FileManager.default.removeItem(at: directory)
    let retry = await BackendArrivalProvisioning.place([record], ports: ports.place)
    #expect(retry.first?.outcome == .waiting)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

  @Test func personBringBackClearsHandMarkThroughActualProfileWriter() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    _ = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    try FileManager.default.removeItem(atPath: f.paths.project(record.key.location.file))
    _ = try await f.custody.disposition(.provisioning(record))
    let restored = try await f.custody.bringBack([f.item(record)], to: .thisMac)
    #expect(restored == [f.item(record)])
    #expect(try await f.custody.notHere().isEmpty)
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.paths.project(record.key.location.file))) == f.memory.open(record.key.sealed))
  }

  @Test func oldRemovalWithoutAuthenticatedPublicationTimeIsUnavailable() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    try await f.custody.retain(.provisioning(record))
    let entry = try await f.entry(.provisioning(record))
    let actor = f.actor()
    let lease = BackendArrivalW8Delete.Lease(account: f.account, attachment: f.attachment)
    await #expect(throws: BackendNativeSigningOwner.Failure.unavailable(.publicationContext)) {
      try await f.custody.arrivalW8Perform(.remove(entry, actor.intent(place: entry.recordId, scope: .everywhere)), lease: lease)
    }
  }

  @Test func cloudRemovalKeepsDeviceBytesAndWritesOnlyHereMark() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    _ = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    let entry = try await f.entry(.provisioning(record))
    let lease = BackendArrivalW8Delete.Lease(account: f.account, attachment: f.attachment)
    _ = try await f.custody.arrivalW8Perform(.delete([f.item(record)], [entry], .cloud, f.actor()), lease: lease)
    #expect(FileManager.default.fileExists(atPath: try f.paths.project(record.key.location.file)))
    let marks = try await f.custody.notHere()
    #expect(marks.first?.mark == .onlyOnThisMac)
  }

  @Test func everywhereRemovalRetainsExactBytesBeforeUnlink() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    _ = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    let entry = try await f.entry(.provisioning(record))
    let lease = BackendArrivalW8Delete.Lease(account: f.account, attachment: f.attachment)
    _ = try await f.custody.arrivalW8Perform(.delete([f.item(record)], [entry], .everywhere, f.actor()), lease: lease)
    #expect(!FileManager.default.fileExists(atPath: try f.paths.project(record.key.location.file)))
    let manual = try await f.owner.manualAccess()
    #expect(try await manual.open(record.key.identity.recordId, record.key.identity.versionId) == f.memory.open(record.key.sealed))
    #expect(try await f.custody.notHere().first?.mark == .notOnThisMac)
  }

  @Test func cancelledDeleteLeaseCannotUnlinkProfileOrWriteIntent() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    _ = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    let entry = try await f.entry(.provisioning(record))
    let retired = CloudArrivalWriteLifetime()
    retired.invalidate()
    let lease = BackendArrivalW8Delete.Lease(account: f.account, attachment: retired)
    await #expect(throws: CancellationError.self) {
      try await f.custody.arrivalW8Perform(.delete([f.item(record)], [entry], .everywhere, f.actor()), lease: lease)
    }
    #expect(FileManager.default.fileExists(atPath: try f.paths.project(record.key.location.file)))
  }

  @Test func verifiedPublicationComesOnlyFromRealSignedIndexRead() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    _ = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    let entry = try await f.entry(.provisioning(record))
    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: [entry],
      intent: f.actor().intent(place: entry.recordId, scope: .everywhere))
    let signed = try await ArrivalB4SignedCatalog.make(entries: pending.entries, intent: pending.intent, committedAt: f.memory.now)
    let index = try await signed.receiver.readAccountCatalog(signed.answer)
    let publication = try #require(index.publication)
    #expect(publication == signed.answer)
    let removed = try #require(index.entries.first)
    let intent = try BackendArrivalW8Delete.intent(removed)
    let lease = BackendArrivalW8Delete.Lease(account: f.account, attachment: f.attachment)
    _ = try await f.custody.arrivalW8Perform(.removeVerified(removed, intent, index.generation,
      try #require(publication.committedAt)), lease: lease)
    #expect(!FileManager.default.fileExists(atPath: try f.paths.project(record.key.location.file)))
    let groups = try await f.custody.binGroups()
    #expect(groups.count == 1)
  }

  @Test func manualBinUsesAcceptedReceiptTimeAndCanPutBackExactBytes() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    _ = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    let entry = try await f.entry(.provisioning(record))
    let lease = BackendArrivalW8Delete.Lease(account: f.account, attachment: f.attachment)
    _ = try await f.custody.arrivalW8Perform(.delete([f.item(record)], [entry], .everywhere, f.actor()), lease: lease)
    guard case .pending(let actions) = try await f.custody.arrivalW8Perform(.pending, lease: lease) else {
      Issue.record("Expected durable pending transaction"); return
    }
    let pending = try #require(actions.first)
    let catalog = try await ArrivalB4SignedCatalog.make(entries: pending.entries, intent: pending.intent, committedAt: f.memory.now + 100)
    let receipt = ArrivalIndexPublished(requestId: catalog.answer.requestId, generation: catalog.answer.generation,
      parentGeneration: .zero, descriptorHash: catalog.answer.descriptorHash, inventory: catalog.answer.inventory,
      sequence: try ArrivalCounter(1), committedAt: f.memory.now + 100)
    // This is a synthetic authenticated publisher answer for S12, never a fabricated verified index.
    _ = try await f.custody.arrivalW8Perform(.published(pending, receipt), lease: lease)
    f.memory.now += 200
    let restored = try await f.custody.putBackGroup(f.actor().group)
    #expect(restored == [f.item(record)])
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.paths.project(record.key.location.file))) == f.memory.open(record.key.sealed))
  }

  @Test func expiredVersionCannotBeActivatedThroughManualPort() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let old = try f.profile(bytes: Data([1]))
    let newer = try f.profile(bytes: Data([2]), version: "30000000-0000-4000-8000-000000000002",
      parents: [old.key.identity.versionId], modifiedAt: 101)
    let ports = await f.owner.provisioningPorts()
    _ = await BackendArrivalProvisioning.place([old], ports: ports.place)
    _ = await BackendArrivalProvisioning.place([newer], ports: ports.place)
    f.memory.now += CloudBinGroup.retentionMilliseconds + 1
    let manual = try await f.owner.manualAccess()
    await #expect(throws: BackendArrivalW8Delete.Failure.expired) {
      try await manual.useVersion(old.key.identity.recordId, old.key.identity.versionId)
    }
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.paths.project(newer.key.location.file))) == Data([2]))
  }

  @Test func staleCloudRemovalCannotMarkOrRemoveANewerHead() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let old = try f.profile(bytes: Data([1]))
    let newer = try f.profile(bytes: Data([2]), version: "30000000-0000-4000-8000-000000000002",
      parents: [old.key.identity.versionId], modifiedAt: 101)
    let ports = await f.owner.provisioningPorts()
    _ = await BackendArrivalProvisioning.place([old], ports: ports.place)
    let previous = try await f.entry(.provisioning(old))
    _ = await BackendArrivalProvisioning.place([newer], ports: ports.place)
    let lease = BackendArrivalW8Delete.Lease(account: f.account, attachment: f.attachment)
    await #expect(throws: BackendNativeSigningOwner.Failure.changed) {
      try await f.custody.arrivalW8Perform(.delete([f.item(old)], [previous], .cloud, f.actor()), lease: lease)
    }
    #expect(try await f.custody.notHere().isEmpty)
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.paths.project(newer.key.location.file))) == Data([2]))
  }

  @Test func putBackPreservesAnEarlierHandDeletionMark() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    _ = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    let path = try f.paths.project(record.key.location.file)
    try FileManager.default.removeItem(atPath: path)
    _ = try await f.custody.disposition(.provisioning(record))
    let entry = try await f.entry(.provisioning(record))
    let lease = BackendArrivalW8Delete.Lease(account: f.account, attachment: f.attachment)
    _ = try await f.custody.arrivalW8Perform(.delete([f.item(record)], [entry], .cloud, f.actor()), lease: lease)
    try await f.acknowledgePending(lease)
    _ = try await f.custody.putBackGroup(f.actor().group)
    #expect(!FileManager.default.fileExists(atPath: path))
    #expect(try await f.custody.notHere().first?.mark == .notOnThisMac)
  }
}

extension ArrivalB4Fixture {
  func entry(_ value: BackendArrivalW3Keys.Value) async throws -> ArrivalEntry {
    let materials = try value.materials.map { BackendArrivalW3Keys.Material(sealed: $0, bytes: try memory.open($0)) }
    let package = BackendArrivalW3Keys.Package(value: value, materials: materials)
    return try BackendArrivalW3Keys.Session.entry(package, body: CloudWire.canonical(package))
  }
  func item(_ record: BackendArrivalProvisioning.Record) -> CloudDeleteItem {
    .init(id: record.key.identity.recordId, kind: "arrival-native-signing", name: record.key.location.file.segments.last ?? "Profile")
  }
  func actor() -> CloudDeleteActor {
    .init(by: .person, mac: Self.device, macName: "Fixture Mac", at: memory.now,
      group: "40000000-0000-4000-8000-000000000001")
  }
  func acknowledgePending(_ lease: BackendArrivalW8Delete.Lease) async throws {
    guard case .pending(let actions) = try await custody.arrivalW8Perform(.pending, lease: lease) else {
      Issue.record("Expected pending transaction"); return
    }
    let pending = try #require(actions.first)
    let catalog = try await ArrivalB4SignedCatalog.make(entries: pending.entries, intent: pending.intent, committedAt: memory.now)
    let receipt = ArrivalIndexPublished(requestId: catalog.answer.requestId, generation: catalog.answer.generation,
      parentGeneration: .zero, descriptorHash: catalog.answer.descriptorHash, inventory: catalog.answer.inventory,
      sequence: try ArrivalCounter(1), committedAt: memory.now)
    _ = try await custody.arrivalW8Perform(.published(pending, receipt), lease: lease)
  }
}

/// Signed metadata fixture uses the production signature, descriptor, ciphertext and inventory
/// validators. It has no ArrivalVerifiedIndex initializer, setter or alternate verification hash.
private struct ArrivalB4SignedCatalog: Sendable {
  let answer: ArrivalIndexAnswer
  let receiver: CloudArrivalReceiver
  private static let subject = "60000000-0000-4000-8000-000000000001"
  private static let root = Data(repeating: 0x2a, count: 32)

  static func make(entries: [ArrivalEntry], intent: ArrivalDeleteIntent, committedAt: Int64) async throws -> Self {
    let signing = P256.Signing.PrivateKey()
    let publicKey = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
    let live = entries.filter { $0.removed == nil }
    let total = try ArrivalWholeSetProof.records(live)
    let leaf = try ArrivalWholeSetProof.records(live.filter { $0.kind == "keys" })
    let branches = try ArrivalWholeSetProof.branches([.init(id: "keys", summary: leaf)])
    let inventory = ArrivalInventory(complete: true, items: try ArrivalCounter(total.count),
      bytes: try ArrivalCounter(total.bytes), root: branches.root,
      kinds: [.init(kind: "keys", items: try ArrivalCounter(leaf.count), bytes: try ArrivalCounter(leaf.bytes), root: leaf.root)])
    let header = ArrivalIndexHeader(projectId: nil, generation: try ArrivalCounter(1), parentGenerations: [.zero],
      scanComplete: true, kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: try ArrivalCounter(total.bytes))
    var plain = try CloudArrivalWire.encode(header)
    plain.append(10)
    for entry in entries.sorted(by: { $0.recordId < $1.recordId }) {
      plain.append(try CloudArrivalWire.encode(entry))
      plain.append(10)
    }
    let wire = Wire(publicKey: publicKey)
    let body = plain
    let descriptor = try await CloudArrivalBundle(context: .init(subject: subject, projectId: nil, kind: "keys",
      storageClass: .secrets, keyEpoch: 1, createdBy: ArrivalB4Fixture.device, createdAt: committedAt,
      format: CloudArrivalWire.indexFormat)).sealIndex(rootKey: root,
        signer: { CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation) },
        read: { offset, count in
          guard offset < body.count else { return Data() }
          let start = Int(offset)
          return body.subdata(in: start..<min(body.count, start + count))
        }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine,
        emit: { _, data in await wire.append(data) })
    await wire.setDescriptor(descriptor)
    let hash = try CloudArrivalWire.descriptorHash(descriptor)
    let requestId = "70000000-0000-4000-8000-000000000001"
    let unsigned = ArrivalPublishIndexRequest(requestId: requestId, scope: "account", projectId: nil,
      parentGeneration: .zero, descriptorHash: hash, indexBundleIds: [descriptor.bundleId],
      inventory: inventory, signature: "", deleteIntent: intent)
    let signature = try signing.signature(for: CloudArrivalWire.indexSignatureMessage(subject: subject, request: unsigned)).rawRepresentation
    let answer = ArrivalIndexAnswer(requestId: requestId, generation: try ArrivalCounter(1), descriptorHash: hash,
      indexBundleIds: [descriptor.bundleId], inventory: inventory, createdBy: ArrivalB4Fixture.device,
      signature: CloudSecretsCrypto.encode(signature), deleteIntent: intent,
      publisherSignPublicJwk: publicKey, committedAt: committedAt)
    return .init(answer: answer, receiver: .init(subject: subject, parts: wire, trust: wire, unlock: wire, placement: wire))
  }

  private actor Wire: ArrivalReceivePartPort, ArrivalReceiveTrustPort, ArrivalUnlockPort, ArrivalPlacementPort {
    let publicKey: CloudPublicJWK
    var data = Data()
    var saved: ArrivalDescriptor?
    init(publicKey: CloudPublicJWK) { self.publicKey = publicKey }
    func append(_ bytes: Data) { data.append(bytes) }
    func setDescriptor(_ value: ArrivalDescriptor) { saved = value }
    func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
      guard let saved, saved.bundleId == bundleId else { throw ArrivalFailure.unavailable }
      return try .init(requestId: "80000000-0000-4000-8000-000000000001",
        descriptorHash: CloudArrivalWire.descriptorHash(saved), descriptor: saved, authorSignPublicJwk: publicKey)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data {
      guard descriptor == saved, partNumber == 1 else { throw ArrivalFailure.unavailable }
      return data
    }
    func authorKey(deviceId: String) throws -> CloudPublicJWK { publicKey }
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
      guard storageClass == .secrets, keyEpoch == 1 else { throw ArrivalFailure.unavailable }
      return ArrivalB4SignedCatalog.root
    }
    func stage(entry: ArrivalEntry) throws { throw ArrivalReceiveFailure.ownerBusy }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) throws { throw ArrivalReceiveFailure.ownerBusy }
    func verifyAndCommit(entry: ArrivalEntry) throws -> ArrivalPlacementReceipt { throw ArrivalReceiveFailure.ownerBusy }
    func abandon(entry: ArrivalEntry) throws { throw ArrivalReceiveFailure.ownerBusy }
  }
}
