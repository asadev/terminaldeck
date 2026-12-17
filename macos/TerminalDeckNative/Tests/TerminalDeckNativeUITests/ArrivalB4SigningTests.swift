import CryptoKit
import Darwin
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

/// These are written fixtures, not native proof. Only this protocol implementation is used;
/// neither SecurityOperations nor a real protected store/keychain/provider is instantiated.
@Suite("ArrivalB4SigningTests", .serialized)
final class ArrivalB4SigningTests: @unchecked Sendable {
  @Test func selectsOneIdentityAndItsChainFromMultiIdentitySource() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let value = try await f.owner.export(f.candidate())
    #expect(value.certificateDER == f.native.leaf)
    #expect(f.native.events.filter { $0.hasPrefix("export:") } == ["export:" + BackendArrivalKeys.Disk.hash(f.native.leaf)])
    #expect(value.bytes != f.native.other)
  }

  @Test(arguments: [BackendNativeSigningOwner.Purpose.appIdentity, .deviceIdentity, .machineIdentity])
  func excludesMachineAndAppIdentities(purpose: BackendNativeSigningOwner.Purpose) async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    f.native.configure { $0.firstPurpose = purpose }
    let snapshot = try await f.owner.discover()
    #expect(!snapshot.candidates.contains { $0.certificateSha256 == BackendArrivalKeys.Disk.hash(f.native.leaf) })
  }

  @Test func excludesKnownIdentityFingerprintsBeforeExport() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    f.memory.excluded = [BackendArrivalKeys.Disk.hash(f.native.leaf)]
    let result = try await f.owner.discover()
    #expect(!result.candidates.contains(f.candidate()))
    await #expect(throws: BackendNativeSigningOwner.Failure.excludedIdentity) { try await f.owner.export(f.candidate()) }
  }

  @Test func rejectsWrongExportLeafInsteadOfTrustingExporterInput() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    f.native.configure { $0.wrongExport = true }
    await #expect(throws: BackendNativeSigningOwner.Failure.verification) { try await f.owner.export(f.candidate()) }
  }

  @Test func rejectsExportContainingAnotherIdentity() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    f.native.configure { $0.extraIdentity = true }
    await #expect(throws: BackendNativeSigningOwner.Failure.verification) { try await f.owner.export(f.candidate()) }
  }

  @Test func exportFailurePreservesKnownCloudIdentity() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.signing()
    f.native.configure { $0.failExport = true }
    let ports = await f.owner.signingPorts()
    let snapshot = await BackendArrivalSigning.capture(known: [record], keyEpoch: 1, ports: ports.capture)
    #expect(snapshot.records.contains(record))
    #expect(!snapshot.complete)
  }

  @Test func captureReplaysExactOriginalRevisionMaterialAndPasswordReference() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    f.native.configure { $0.otherPurpose = .machineIdentity }
    let ports = await f.owner.signingPorts()
    let first = await BackendArrivalSigning.capture(known: [], keyEpoch: 1, ports: ports.capture)
    #expect(first.complete)
    #expect(first.records.count == 1)
    let second = await BackendArrivalSigning.capture(known: first.records, keyEpoch: 1, ports: ports.capture)
    #expect(second.records == first.records)
    #expect(f.native.passwordGenerations == 1)
  }

  @Test func incompleteConfiguredRootsAreUnavailableNotEmptyCoverage() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    f.memory.complete = false
    await #expect(throws: BackendNativeSigningOwner.Failure.unavailable(.configuredRoots)) { try await f.owner.discover() }
  }

  @Test func unclassifiedIdentityWaitsInsteadOfBeingLabelledMachineBound() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    f.native.configure { $0.firstPurpose = .unclassifiedIdentity }
    let result = try await f.owner.discover()
    #expect(!result.waiting.isEmpty)
    #expect(!result.candidates.contains(f.candidate()))
  }

  @Test func importsThroughOnlyExplicitNativeOperations() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let result = await BackendArrivalSigning.importIdentity(try f.signing(), ports: await f.owner.signingPorts().place)
    #expect(result.outcome == .applied)
    let permitted = ["create", "unlock", "inspect", "import"]
    #expect(f.native.events.allSatisfy { permitted.contains($0) })
    #expect(result.keychain == (try BackendArrivalSigning.managedKeychain()))
  }

  @Test func nativeInterfaceHasNoRegistrationDefaultLoginOrSearchMutation() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    _ = await BackendArrivalSigning.importIdentity(try f.signing(), ports: await f.owner.signingPorts().place)
    #expect(f.native.events.contains("create"))
    #expect(!f.native.events.contains { event in ["register", "default", "login", "search-list", "process"].contains(event) })
  }

  @Test func existingDestinationWithoutManagedReferenceNeverRegeneratesPassword() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    try f.createDestination()
    let result = await BackendArrivalSigning.importIdentity(try f.signing(), ports: await f.owner.signingPorts().place)
    #expect(result.outcome == .waiting)
    #expect(f.native.passwordGenerations == 0)
    #expect(!f.native.events.contains("create"))
  }

  @Test func lockedReferenceNeverRegeneratesPassword() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    _ = try await f.custody.managedPassword(createIfMissing: true, generate: f.native.randomPassword)
    let count = f.native.passwordGenerations
    f.memory.locked = true
    await #expect(throws: CloudFailure.secretsLocked) {
      try await f.custody.managedPassword(createIfMissing: false, generate: f.native.randomPassword)
    }
    #expect(f.native.passwordGenerations == count)
  }

  @Test func managedReferenceSurvivesKeeperRecreation() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let first = try await f.custody.managedPassword(createIfMissing: true, generate: f.native.randomPassword)
    let next = BackendArrivalB4SigningCustody(environment: f.environment)
    let second = try await next.managedPassword(createIfMissing: false, generate: f.native.randomPassword)
    #expect(first == second)
    #expect(f.native.passwordGenerations == 1)
  }

  @Test func secretReferenceResolutionNeverEntersCommandArgumentsOrDiagnostics() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    _ = await BackendArrivalSigning.importIdentity(try f.signing(), ports: await f.owner.signingPorts().place)
    #expect(f.native.events.allSatisfy { !$0.contains("fixture-password") })
    let pointer = try #require(f.memory.pointerBytes)
    #expect(!String(decoding: pointer, as: UTF8.self).contains("fixture-password"))
  }

  @Test func independentCertificateReadbackRejectsEchoedInputDigest() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    f.native.configure { $0.echoDigest = true }
    let result = await BackendArrivalSigning.importIdentity(try f.signing(), ports: await f.owner.signingPorts().place)
    #expect(result.outcome == .waiting)
    #expect(result.reason == .verificationFailed)
    #expect(try f.stagedNames().isEmpty)
  }

  @Test func certificatePresenceWithoutExplicitKeychainIdentityIsInsufficient() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    f.native.configure { $0.hideIdentity = true }
    let result = await BackendArrivalSigning.importIdentity(try f.signing(), ports: await f.owner.signingPorts().place)
    #expect(result.outcome == .waiting)
  }

  @Test func certificateAndIdentityMustHaveSameLeafSHA1() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let good = try f.signing()
    let altered = BackendArrivalSigning.Record(identity: good.identity, file: good.file, kind: good.kind,
      sealed: good.sealed, password: good.password, certificateSha256: good.certificateSha256,
      certificateSha1: String(repeating: "a", count: 40), keyEpoch: good.keyEpoch)
    let result = await BackendArrivalSigning.importIdentity(altered, ports: await f.owner.signingPorts().place)
    #expect(result.outcome == .waiting)
  }

  @Test func unsupportedCommandIsRefusedBeforeAnyNativeCall() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    await #expect(throws: BackendNativeSigningOwner.Failure.invalidCommand) {
      try await f.owner.security(.init([.literal("create-keychain"), .literal("arbitrary")]))
    }
    #expect(f.native.events.isEmpty)
  }

  @Test func wrongExplicitKeychainIsRefused() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    await #expect(throws: BackendNativeSigningOwner.Failure.invalidCommand) {
      try await f.owner.security(.init([.literal("find-certificate"), .literal("-a"), .literal("-p"), .literal("/not-owned")]))
    }
  }

  @Test func privateStagingUses0700Parents0600SingleLinkFiles() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    try await f.custody.prepareWriter()
    let ports = await f.owner.signingPorts()
    let staged = try await ports.place.stage(Data([1, 2, 3]))
    let file = try f.paths.project(staged.file)
    var info = stat()
    #expect(lstat(file, &info) == 0)
    #expect(info.st_mode & 0o777 == 0o600)
    #expect(info.st_nlink == 1)
    #expect(lstat(URL(fileURLWithPath: file).deletingLastPathComponent().path, &info) == 0)
    #expect(info.st_mode & 0o777 == 0o700)
    try await ports.place.discard(staged)
    #expect(!FileManager.default.fileExists(atPath: file))
  }

  @Test func stagingSymlinkIsRefusedBeforeSecretWrite() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    try f.installStagingSymlink()
    try await f.custody.prepareWriter()
    let ports = await f.owner.signingPorts()
    await #expect(throws: (any Error).self) { try await ports.place.stage(Data([1, 2, 3])) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.outside.path).isEmpty)
  }

  @Test func hardlinkedManagedKeychainIsRefused() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    try f.createDestination()
    let destination = try f.paths.project(BackendArrivalSigning.managedKeychain())
    #expect(link(destination, f.outside.appendingPathComponent("second").path) == 0)
    let result = await BackendArrivalSigning.importIdentity(try f.signing(), ports: await f.owner.signingPorts().place)
    #expect(result.outcome == .waiting)
    #expect(f.native.events.isEmpty)
  }

  @Test func failedImportCleansOwnedStagingFile() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    f.native.configure { $0.failImport = true }
    let result = await BackendArrivalSigning.importIdentity(try f.signing(), ports: await f.owner.signingPorts().place)
    #expect(result.outcome == .waiting)
    #expect(try f.stagedNames().isEmpty)
  }

  @Test func partialStagingFailureCleansBeforeReturningAHandle() throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let disk = try BackendArrivalB4SigningDisk(paths: f.paths, beforeStageAdoption: { throw BackendNativeSigningOwner.Failure.io })
    #expect(throws: BackendNativeSigningOwner.Failure.io) { try disk.stage(Data([0, 1, 2])) }
    #expect(try f.stagedNames().isEmpty)
  }

  @Test func partialCleanupNeverUnlinksAReplacedForeignName() throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let directory = try f.paths.project(BackendArrivalSigning.stagingDirectory())
    let disk = try BackendArrivalB4SigningDisk(paths: f.paths, beforeStageAdoption: {
      let name = try #require(FileManager.default.contentsOfDirectory(atPath: directory).first)
      let path = URL(fileURLWithPath: directory).appendingPathComponent(name)
      try FileManager.default.moveItem(at: path, to: f.outside.appendingPathComponent("moved-original"))
      try Data([42]).write(to: path)
      throw BackendNativeSigningOwner.Failure.io
    })
    #expect(throws: BackendNativeSigningOwner.Failure.cleanupIncomplete) { try disk.stage(Data([1, 2, 3])) }
    let name = try #require(FileManager.default.contentsOfDirectory(atPath: directory).first)
    #expect(try Data(contentsOf: URL(fileURLWithPath: directory).appendingPathComponent(name)) == Data([42]))
  }

  @Test func alreadyPresentRechecksIdentityInsideFinalWriter() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.signing()
    let ports = await f.owner.signingPorts()
    _ = await BackendArrivalSigning.importIdentity(record, ports: ports.place)
    f.native.configure { $0.disappearAtInspection = $0.inspectionCount + 5 }
    let result = await BackendArrivalSigning.importIdentity(record, ports: ports.place)
    #expect(result.outcome == .waiting)
    #expect(f.native.events.filter { $0 == "import" }.count == 1)
  }

  @Test func ambiguousInitialPlacementStaysUnavailableWithoutGuessingAHandDeletion() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let record = try f.signing()
    f.native.configure { $0.failImport = true }
    let ports = await f.owner.signingPorts()
    _ = await BackendArrivalSigning.importIdentity(record, ports: ports.place)
    f.native.configure { $0.failImport = false }
    let retry = await BackendArrivalSigning.importIdentity(record, ports: ports.place)
    #expect(retry.outcome == .waiting)
    #expect(retry.reason == .ownerUnavailable)
    #expect(f.native.events.filter { $0 == "import" }.count == 1)
    #expect(try await f.custody.notHere().isEmpty)
  }

  @Test func wrongCleanupHandleCannotUnlinkOwnedStage() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    try await f.custody.prepareWriter()
    let ports = await f.owner.signingPorts()
    let staged = try await ports.place.stage(Data([1]))
    await #expect(throws: BackendNativeSigningOwner.Failure.unsafePath) {
      try await ports.place.discard(.init(file: staged.file, handle: "wrong"))
    }
    #expect(FileManager.default.fileExists(atPath: try f.paths.project(staged.file)))
    try await ports.place.discard(staged)
  }

  @Test func ownedStagingCleanupStillRunsAfterAccountCancellation() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    try await f.custody.prepareWriter()
    let ports = await f.owner.signingPorts()
    let staged = try await ports.place.stage(Data([7, 8, 9]))
    let path = try f.paths.project(staged.file)
    f.account.invalidate()
    try await ports.place.discard(staged)
    #expect(!FileManager.default.fileExists(atPath: path))
  }

  @Test func accountCancellationInsideWriterPreventsNativeCreation() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    f.memory.invalidateBeforeWrite = true
    let result = await BackendArrivalSigning.importIdentity(try f.signing(), ports: await f.owner.signingPorts().place)
    #expect(result.outcome == .waiting)
    #expect(!f.native.events.contains("create"))
  }

  @Test func attachmentCancellationAtTransitiveFinalWriteIsFenced() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let authority = BackendArrivalW3Keys.MutationAuthority(account: f.account, attachment: f.attachment)
    f.memory.invalidateAttachmentBeforeWrite = true
    await #expect(throws: CancellationError.self) {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(authority) {
        try await f.custody.managedPassword(createIfMissing: true, generate: f.native.randomPassword)
      }
    }
    #expect(f.memory.pointerBytes == nil)
  }

  @Test func deletionLeaseAlsoKeepsTheW3AttachmentFenceAtFinalMutation() async throws {
    // A missing publication owner refuses before the writer. First prove this same fixture
    // can prepare the delete, then revoke W3 at the actual native final-mutation boundary.
    let control = try ArrivalG41Fixture()
    defer { control.clean() }
    let controlValue = try control.profile()
    try await control.place(controlValue)
    let pending = try await control.remove(controlValue, scope: .everywhere)
    #expect(pending.entries.count == 1)

    let f = try ArrivalG41Fixture()
    defer { f.clean() }
    let value = try f.profile()
    try await f.place(value)
    let entry = try f.entry(value)
    let item = try #require(try await f.custody.arrivalW8Item(entry))
    let pointer = try f.store.pointer()
    let writes = f.store.pointerWrites
    let path = try f.managed(value)
    let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
    let authority = BackendArrivalW3Keys.MutationAuthority(account: f.account, attachment: f.attachment)
    f.store.beforeWriter { f.attachment.invalidate() }
    await #expect(throws: CancellationError.self) {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(authority) {
        try await f.custody.arrivalW8Perform(.delete([item], [entry], .everywhere, f.actor()), lease: f.lease)
      }
    }
    #expect(!f.attachment.isActive)
    #expect(try f.store.pointer() == pointer)
    #expect(f.store.pointerWrites == writes)
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == bytes)
  }

  @Test func nativeReservationExcludesASecondOwnerAcrossAwait() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let disk = try BackendArrivalB4SigningDisk(paths: f.paths)
    let held = try disk.reserve()
    defer { held.release() }
    let other = try BackendArrivalB4SigningDisk(paths: f.paths)
    #expect(throws: ArrivalReceiveFailure.ownerBusy) { try other.reserve() }
  }

  @Test func materializedPasswordsReuseOpaqueDurableReferences() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let material = f.memory.seal(Data("fixture-import-password".utf8))
    let first = try await f.custody.materializePassword(material)
    let second = try await f.custody.materializePassword(material)
    #expect(first == second)
    #expect(UUID(uuidString: first) != nil)
    let opened = try await f.custody.password(reference: first)
    #expect(opened == Data("fixture-import-password".utf8))
  }

  @Test func anEmptyImportPasswordIsNotReplacedOrTreatedAsMissingManagedPassword() async throws {
    let f = try ArrivalB4Fixture()
    defer { f.cleanup() }
    let original = try f.signing()
    let record = BackendArrivalSigning.Record(identity: original.identity, file: original.file, kind: original.kind,
      sealed: original.sealed, password: f.memory.seal(Data()), certificateSha256: original.certificateSha256,
      certificateSha1: original.certificateSha1, keyEpoch: original.keyEpoch)
    let result = await BackendArrivalSigning.importIdentity(record, ports: await f.owner.signingPorts().place)
    #expect(result.outcome == .applied)
    #expect(f.native.passwordGenerations == 1)
  }
}

/// Shared fixture helpers are confined to the two new B4 test files.
final class ArrivalB4Fixture: @unchecked Sendable {
  static let device = "10000000-0000-4000-8000-000000000001"
  static let record = "20000000-0000-4000-8000-000000000001"
  static let version = "30000000-0000-4000-8000-000000000001"
  static let parent = "30000000-0000-4000-8000-000000000000"
  let root: URL
  let outside: URL
  let paths: BackendArrivalPaths
  let source: PortablePath
  let custom: PortablePath
  let native: Native
  let memory: Memory
  let account = CloudArrivalWriteLifetime()
  let attachment = CloudArrivalWriteLifetime()
  let environment: BackendArrivalB4SigningCustody.Environment
  let custody: BackendArrivalB4SigningCustody
  let owner: BackendNativeSigningOwner

  init() throws {
    root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-b4-" + UUID().uuidString)
    outside = root.appendingPathComponent("outside")
    let home = root.appendingPathComponent("home")
    let deck = root.appendingPathComponent("deck")
    for url in [home, deck, outside] {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    paths = try .init(anchors: [
      .init(identity: PortablePath(anchor: .home), localPath: home.path),
      .init(identity: PortablePath(anchor: .deck), localPath: deck.path)
    ], caseInsensitive: false)
    source = try PortablePath(anchor: .home, segments: ["Keys", "source.keychain-db"])
    custom = try PortablePath(anchor: .home, segments: ["ConfiguredProfiles"])
    let localSource = try paths.project(source)
    try FileManager.default.createDirectory(at: URL(fileURLWithPath: localSource).deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([0]).write(to: URL(fileURLWithPath: localSource))
    for path in try BackendArrivalProvisioning.conventionalRoots() + [custom] {
      try FileManager.default.createDirectory(atPath: paths.project(path), withIntermediateDirectories: true)
    }
    native = Native(source: localSource)
    memory = Memory(pointer: root.appendingPathComponent("fixture-protected-pointer"))
    let memory = memory
    let account = account
    let attachment = attachment
    let paths = paths
    let source = source
    let custom = custom
    let environment = BackendArrivalB4SigningCustody.Environment(device: Self.device, deviceName: "Fixture Mac", paths: paths,
      pointer: .init(read: { try memory.readPointer() }, write: { try memory.writePointer($0) }),
      seal: { memory.seal($0) }, open: { try memory.open($0) },
      check: { try account.check(); try attachment.check() }, enabled: { memory.enabled },
      writer: { _, _, operation in
        if memory.invalidateBeforeWrite { account.invalidate() }
        if memory.invalidateAttachmentBeforeWrite { attachment.invalidate() }
        if let lease = BackendArrivalB4SigningCustody.currentDeleteLease {
          try lease.withMutation {
            try NativeArrivalB4Signing.finalMutationUnderAccount(account, operation: operation)
          }
        } else if BackendArrivalW3Keys.mutationAuthority != nil {
          try BackendArrivalW3Keys.withCurrentOwnerMutation(operation)
        } else { try account.withMutation { try attachment.withMutation(operation) } }
      }, configuredRoots: { .init(keychains: [source], provisioning: [custom],
        excludedCertificateHashes: memory.excluded, complete: memory.complete) }, serviceTime: { memory.now })
    self.environment = environment
    custody = BackendArrivalB4SigningCustody(environment: environment)
    owner = try BackendNativeSigningOwner(paths: paths, operations: native, custody: custody,
      access: .init(seal: { memory.seal($0) }, open: { try memory.open($0) },
        check: { try account.check(); try attachment.check() }, capture: { try $0() }))
    try custody.bindNativeOwner(owner)
  }

  func cleanup() { try? FileManager.default.removeItem(at: root) }
  func candidate() -> BackendArrivalSigning.Candidate {
    .init(file: source, kind: .signingIdentity, certificateSha256: BackendArrivalKeys.Disk.hash(native.leaf))
  }
  func signing() throws -> BackendArrivalSigning.Record {
    .init(identity: .init(recordId: Self.record, versionId: Self.version, parents: [Self.parent], originDeviceId: Self.device, modifiedAt: 100),
      file: source, kind: .signingIdentity, sealed: memory.seal(native.archive),
      password: memory.seal(Data("fixture-import-password".utf8)),
      certificateSha256: BackendArrivalKeys.Disk.hash(native.leaf),
      certificateSha1: Insecure.SHA1.hash(data: native.leaf).map { String(format: "%02x", $0) }.joined(), keyEpoch: 1)
  }
  func profile(bytes: Data = Data([0x30, 0x04, 0xa0, 0xff, 0x00, 0x7f]),
    version: String = ArrivalB4Fixture.version, parents: [String] = [ArrivalB4Fixture.parent], modifiedAt: Int64 = 100,
    name: String = "example.mobileprovision") throws -> BackendArrivalProvisioning.Record {
    let root = try BackendArrivalProvisioning.conventionalRoots()[0]
    let file = try PortablePath(anchor: root.anchor, segments: root.segments + [name])
    return .init(key: .init(identity: .init(recordId: Self.record, versionId: version, parents: parents,
      originDeviceId: Self.device, modifiedAt: modifiedAt), location: .init(file: file, category: .profile),
      sealed: memory.seal(bytes), keyEpoch: 1))
  }
  func createDestination() throws {
    let path = try paths.project(BackendArrivalSigning.managedKeychain())
    try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try Data([0]).write(to: URL(fileURLWithPath: path))
    #expect(chmod(path, 0o600) == 0)
  }
  func stagedNames() throws -> [String] {
    let path = try paths.project(BackendArrivalSigning.stagingDirectory())
    if !FileManager.default.fileExists(atPath: path) { return [] }
    return try FileManager.default.contentsOfDirectory(atPath: path)
  }
  func installStagingSymlink() throws {
    let path = try paths.project(BackendArrivalSigning.stagingDirectory())
    try FileManager.default.createDirectory(at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: outside.path)
  }

  final class Memory: @unchecked Sendable {
    private struct State {
      var raw: [String: Data] = [:]
      var locked = false
      var complete = true
      var enabled = true
      var excluded: Set<String> = []
      var invalidateBeforeWrite = false
      var invalidateAttachmentBeforeWrite = false
      var now: Int64 = 1_000_000
    }
    private let lock = NSLock()
    private var state = State()
    let pointer: URL
    init(pointer: URL) { self.pointer = pointer }
    var locked: Bool { get { lock.withLock { state.locked } } set { lock.withLock { state.locked = newValue } } }
    var complete: Bool { get { lock.withLock { state.complete } } set { lock.withLock { state.complete = newValue } } }
    var enabled: Bool { get { lock.withLock { state.enabled } } set { lock.withLock { state.enabled = newValue } } }
    var excluded: Set<String> { get { lock.withLock { state.excluded } } set { lock.withLock { state.excluded = newValue } } }
    var invalidateBeforeWrite: Bool { get { lock.withLock { state.invalidateBeforeWrite } } set { lock.withLock { state.invalidateBeforeWrite = newValue } } }
    var invalidateAttachmentBeforeWrite: Bool { get { lock.withLock { state.invalidateAttachmentBeforeWrite } } set { lock.withLock { state.invalidateAttachmentBeforeWrite = newValue } } }
    var now: Int64 { get { lock.withLock { state.now } } set { lock.withLock { state.now = newValue } } }
    var pointerBytes: Data? { try? readPointer() }
    func seal(_ bytes: Data) -> BackendArrivalKeys.Sealed {
      lock.withLock {
        let ref = UUID().uuidString.lowercased()
        state.raw[ref] = bytes
        return .init(reference: ref, rawBytes: Int64(bytes.count), rawSha256: BackendArrivalKeys.Disk.hash(bytes))
      }
    }
    func open(_ sealed: BackendArrivalKeys.Sealed) throws -> Data {
      try lock.withLock {
        guard !state.locked else { throw CloudFailure.secretsLocked }
        guard let bytes = state.raw[sealed.reference], sealed.rawBytes == Int64(bytes.count),
          sealed.rawSha256 == BackendArrivalKeys.Disk.hash(bytes) else { throw BackendNativeSigningOwner.Failure.verification }
        return bytes
      }
    }
    func readPointer() throws -> Data? {
      guard !locked else { throw CloudFailure.secretsLocked }
      if !FileManager.default.fileExists(atPath: pointer.path) { return nil }
      return try Data(contentsOf: pointer)
    }
    func writePointer(_ bytes: Data) throws {
      guard !locked else { throw CloudFailure.secretsLocked }
      try bytes.write(to: pointer, options: .atomic)
      guard chmod(pointer.path, 0o600) == 0 else { throw BackendNativeSigningOwner.Failure.io }
    }
  }

  final class Native: BackendNativeSigningOwner.Operations, @unchecked Sendable {
    typealias Owner = BackendNativeSigningOwner
    let leaf = Data([0x30, 0x03, 0x01, 0x00, 0xaa])
    let issuer = Data([0x30, 0x03, 0x02, 0x00, 0xbb])
    let other = Data([0x30, 0x03, 0x03, 0x00, 0xcc])
    let archive = Data("synthetic-pkcs12-one-identity".utf8)
    let source: String
    struct State {
      var events: [String] = []
      var firstPurpose = Owner.Purpose.codeSigning
      var otherPurpose = Owner.Purpose.codeSigning
      var wrongExport = false
      var extraIdentity = false
      var failExport = false
      var failImport = false
      var hideIdentity = false
      var echoDigest = false
      var imported = false
      var sourcePresent = true
      var passwordGenerations = 0
      var inspectionCount = 0
      var disappearAtInspection: Int?
    }
    private let lock = NSLock()
    private var state = State()
    init(source: String) { self.source = source }
    func configure(_ operation: (inout State) -> Void) { lock.withLock { operation(&state) } }
    var events: [String] { lock.withLock { state.events } }
    var passwordGenerations: Int { lock.withLock { state.passwordGenerations } }
    func sourceKeychains() -> [String] { [source] }
    func identities(in source: String) throws -> [Owner.LogicalIdentity] {
      lock.withLock {
        guard state.sourcePresent else { return [] }
        return [.init(source: source, certificateDER: leaf, chainDER: [leaf, issuer], purpose: state.firstPurpose),
          .init(source: source, certificateDER: other, chainDER: [other], purpose: state.otherPurpose)]
      }
    }
    func export(_ identity: Owner.LogicalIdentity, password: Data) throws -> Data {
      try lock.withLock {
        state.events.append("export:" + BackendArrivalKeys.Disk.hash(identity.certificateDER))
        if state.failExport { throw Owner.Failure.nativeStatus(-1) }
        return archive
      }
    }
    func inspectExport(_ bytes: Data, password: Data) throws -> Owner.ExportInspection {
      try lock.withLock {
        guard bytes == archive else { throw Owner.Failure.verification }
        return .init(identityCertificateDER: state.extraIdentity ? [leaf, other] : [state.wrongExport ? other : leaf], chainDER: [leaf, issuer])
      }
    }
    func randomPassword() -> Data {
      lock.withLock { state.passwordGenerations += 1 }
      return Data("fixture-password-random".utf8)
    }
    func createIsolated(at path: String, password: Data) throws {
      lock.withLock { state.events.append("create") }
      try Data([0]).write(to: URL(fileURLWithPath: path))
      guard chmod(path, 0o600) == 0 else { throw Owner.Failure.io }
    }
    func unlock(at path: String, password: Data) { lock.withLock { state.events.append("unlock") } }
    func importIdentity(_ bytes: Data, at path: String, password: Data) throws {
      try lock.withLock {
        state.events.append("import")
        if state.failImport { throw Owner.Failure.nativeStatus(-1) }
        state.imported = true
      }
    }
    func addCertificate(_ bytes: Data, at path: String) { lock.withLock { state.events.append("certificate"); state.imported = true } }
    func inspect(at path: String) -> Owner.Inspection {
      lock.withLock {
        state.events.append("inspect")
        state.inspectionCount += 1
        if let limit = state.disappearAtInspection, state.inspectionCount >= limit { state.imported = false }
        guard state.imported else { return .init(certificateDER: [], identityCertificateDER: []) }
        let certificate = state.echoDigest ? Data(BackendArrivalKeys.Disk.hash(leaf).utf8) : leaf
        return .init(certificateDER: [certificate, issuer], identityCertificateDER: state.hideIdentity ? [] : [leaf])
      }
    }
    func remove(certificateDER: Data, identity: Bool, at path: String) {
      lock.withLock { state.events.append("remove"); state.imported = false }
    }
  }
}
