import Darwin
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

/// A profile that comes from another Mac is placed in the app's own copy, never in the folder Xcode and macOS keep
/// (decision Q3 of the signing custody, 26 Nov); a removal touches that copy only, and only once the Cloud accepted it.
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
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.managed(record))) == bytes)
    #expect(!FileManager.default.fileExists(atPath: try f.paths.project(record.key.location.file)), "the system's own profile folder is never written")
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
    let path = try f.managed(record, folder: true), original = try f.paths.project(record.key.location.file)
    let local = Data("different synthetic signed bytes".utf8)
    try local.write(to: URL(fileURLWithPath: path))
    try local.write(to: URL(fileURLWithPath: original))
    let placed = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    #expect(placed.first?.outcome == .waiting)
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == local)
    #expect(try Data(contentsOf: URL(fileURLWithPath: original)) == local)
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
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.managed(newer))) == Data([9, 8, 7]))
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
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.managed(newer))) == Data([2]))
  }

  @Test func profileFileAndParentModesArePrivate() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    _ = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    let path = try f.managed(record)
    var info = stat()
    #expect(lstat(path, &info) == 0)
    #expect(info.st_mode & 0o777 == 0o600)
    #expect(info.st_nlink == 1)
    #expect(lstat(URL(fileURLWithPath: path).deletingLastPathComponent().path, &info) == 0)
    #expect(info.st_mode & 0o777 == 0o700)
  }

  @Test(arguments: [false, true])
  func symlinkDestinationNeverChangesOutsideMaterial(managed: Bool) async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    let outside = f.outside.appendingPathComponent("untouched")
    try Data([5]).write(to: outside)
    let path = managed ? try f.managed(record, folder: true) : try f.paths.project(record.key.location.file)
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: outside.path)
    let placed = await BackendArrivalProvisioning.place([record], ports: await f.owner.provisioningPorts().place)
    #expect(placed.first?.outcome == .waiting)
    #expect(try Data(contentsOf: outside) == Data([5]))
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: path) == outside.path)
  }

  @Test func hardlinkDestinationIsNotAcceptedAsPrivatePlacement() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    let outside = f.outside.appendingPathComponent("untouched")
    try f.memory.open(record.key.sealed).write(to: outside)
    #expect(link(outside.path, try f.managed(record, folder: true)) == 0)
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
    #expect(!FileManager.default.fileExists(atPath: try f.managed(record)))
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
    #expect(!FileManager.default.fileExists(atPath: try f.managed(record)))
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
    let path = try f.managed(record)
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
    try FileManager.default.removeItem(atPath: f.managed(record))
    let newer = try f.profile(bytes: Data([9]), version: "30000000-0000-4000-8000-000000000002",
      parents: [record.key.identity.versionId], modifiedAt: 999)
    let retry = await BackendArrivalProvisioning.place([newer], ports: ports.place)
    #expect(retry.first?.outcome == .suppressed)
    #expect(!FileManager.default.fileExists(atPath: try f.managed(record)))
  }

  @Test func disappearedWholeRootIsUnavailableInsteadOfEmptyOrRecreated() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.profile()
    let ports = await f.owner.provisioningPorts()
    _ = await BackendArrivalProvisioning.place([record], ports: ports.place)
    let directory = URL(fileURLWithPath: try f.managed(record)).deletingLastPathComponent()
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
    try FileManager.default.removeItem(atPath: f.managed(record))
    _ = try await f.custody.disposition(.provisioning(record))
    let restored = try await f.custody.bringBack([f.item(record)], to: .thisMac)
    #expect(restored == [f.item(record)])
    #expect(try await f.custody.notHere().isEmpty)
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.managed(record))) == f.memory.open(record.key.sealed))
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
    let f = try ArrivalG41Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    let pending = try await f.remove(value, scope: .cloud)
    #expect(try await f.custody.notHere().isEmpty, "no mark before the Cloud accepted the removal")
    let receipt = try await f.service.publish(pending)
    try await f.custody.arrivalRecordPublication(receipt, requestId: receipt.requestId)
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.managed(value))) == Data([1, 2, 3]))
    let marks = try await f.custody.notHere()
    #expect(marks.count == 1)
    #expect(marks.first?.mark == .onlyOnThisMac)
  }

  @Test func everywhereRemovalRetainsExactBytesBeforeUnlink() async throws {
    let f = try ArrivalG41Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    let pending = try await f.remove(value, scope: .everywhere)
    let manual = try await f.nativeOwner().manualAccess()
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.managed(value))) == Data([1, 2, 3]), "nothing goes before the Cloud accepted the removal")
    #expect(try await manual.open(value.identity.recordId, value.identity.versionId) == Data([1, 2, 3]))
    let receipt = try await f.service.publish(pending)
    try await f.custody.arrivalRecordPublication(receipt, requestId: receipt.requestId)
    #expect(!FileManager.default.fileExists(atPath: try f.managed(value)))
    #expect(try await manual.open(value.identity.recordId, value.identity.versionId) == Data([1, 2, 3]))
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
    #expect(FileManager.default.fileExists(atPath: try f.managed(record)))
  }

  @Test func verifiedPublicationComesOnlyFromRealSignedIndexRead() async throws {
    let f = try ArrivalG41Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    let entry = try f.entry(value)
    _ = try await f.service.catalog([entry])
    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: [entry],
      intent: f.actor().intent(place: entry.recordId, scope: .everywhere))
    let receipt = try await f.service.publish(pending)
    // The service's index is sealed, signed and read back through the production receiver.
    let index = try await f.service.verified(receipt)
    let publication = try #require(index.publication)
    #expect(publication.requestId == receipt.requestId)
    let removed = try #require(index.entries.first)
    let intent = try BackendArrivalW8Delete.intent(removed), committedAt = try #require(publication.committedAt)
    // The right words alone are no authority: the keeper must have taken that index in first.
    await #expect(throws: BackendNativeSigningOwner.Failure.verification) {
      _ = try await f.custody.arrivalW8Perform(.removeVerified(removed, intent, index.generation, committedAt), lease: f.lease)
    }
    #expect(FileManager.default.fileExists(atPath: try f.managed(value)))
    try await f.custody.arrivalAdoptCatalog(index)
    _ = try await f.custody.arrivalW8Perform(.removeVerified(removed, intent, index.generation, committedAt), lease: f.lease)
    #expect(!FileManager.default.fileExists(atPath: try f.managed(value)))
    let groups = try await f.custody.binGroups()
    #expect(groups.count == 1)
  }

  @Test func manualBinUsesAcceptedReceiptTimeAndCanPutBackExactBytes() async throws {
    let f = try ArrivalG41Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    let entry = try f.entry(value)
    let item = try #require(try await f.custody.arrivalW8Item(entry))
    // Asked for on a Mac that was offline for more than 30 days: the Bin counts from the Cloud's acceptance.
    let actor = CloudDeleteActor(by: .person, mac: ArrivalB4Fixture.device, macName: "Local work Mac",
      at: ArrivalG41Fixture.now - CloudBinGroup.retentionMilliseconds - 1, group: ArrivalG41Fixture.group)
    _ = try await f.custody.arrivalW8Perform(.delete([item], [entry], .everywhere, actor), lease: f.lease)
    let pending = try #require(try await f.pending(f.custody).first)
    #expect(try await f.custody.binGroups().isEmpty)
    await #expect(throws: BackendNativeSigningOwner.Failure.changed) { _ = try await f.custody.putBackGroup(actor.group) }
    let receipt = try await f.service.publish(pending)
    try await f.custody.arrivalRecordPublication(receipt, requestId: receipt.requestId)
    #expect(!FileManager.default.fileExists(atPath: try f.managed(value)))
    #expect(try await f.custody.binGroups().map(\.id) == [actor.group])
    let restored = try await f.custody.putBackGroup(actor.group)
    #expect(restored == [item])
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.managed(value))) == Data([1, 2, 3]))
    #expect(try await f.custody.notHere().isEmpty)
    #expect(try await f.custody.binGroups().isEmpty)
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
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.managed(newer))) == Data([2]))
  }

  @Test func staleCloudRemovalCannotMarkOrRemoveANewerHead() async throws {
    let f = try ArrivalG41Fixture()
    defer { f.clean() }
    let old = try f.profile(bytes: Data([1]))
    let newer = try f.profile(bytes: Data([2]), version: ArrivalG41Fixture.second, parents: [old.identity.versionId], at: 101)
    try await f.place(old)
    let previous = try f.entry(old)
    let item = try #require(try await f.custody.arrivalW8Item(previous))
    guard case .provisioning(let record) = newer else { Issue.record("Expected a profile"); return }
    let ports = try await f.nativeOwner().provisioningPorts()
    let placed = await BackendArrivalProvisioning.place([record], ports: ports.place)
    #expect(placed.first?.outcome == .applied)
    await #expect(throws: BackendNativeSigningOwner.Failure.changed) {
      _ = try await f.custody.arrivalW8Perform(.delete([item], [previous], .cloud, f.actor()), lease: f.lease)
    }
    #expect(try await f.pending(f.custody).isEmpty)
    #expect(try await f.custody.notHere().isEmpty)
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.managed(newer))) == Data([2]))
  }

  @Test func putBackPreservesAnEarlierHandDeletionMark() async throws {
    let f = try ArrivalG41Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    let path = try f.managed(value)
    try FileManager.default.removeItem(atPath: path)
    #expect(try await f.custody.disposition(value) == .notOnThisDevice)
    let pending = try await f.remove(value, scope: .cloud)
    let receipt = try await f.service.publish(pending)
    try await f.custody.arrivalRecordPublication(receipt, requestId: receipt.requestId)
    _ = try await f.custody.putBackGroup(ArrivalG41Fixture.group)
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
  /// Where the app keeps its own copy of a profile. `folder`: make the folder first, as a placement would, for a test that
  /// lays something there before it.
  func managed(_ record: BackendArrivalProvisioning.Record, folder: Bool = false) throws -> String {
    let path = try paths.project(BackendArrivalB4SigningCustody.arrivalManagedPath(.provisioning(record)))
    if folder {
      try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(),
        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    return path
  }
}
