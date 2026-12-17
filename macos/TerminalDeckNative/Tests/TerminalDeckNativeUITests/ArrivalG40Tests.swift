import CryptoKit
import Darwin
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

/// Write-only fixtures. Native calls are injected, bytes/keys/accounts are synthetic and every
/// file is below this fixture's scratch root. No real Keychain or provider is opened.
@Suite("ArrivalG40Tests", .serialized)
final class ArrivalG40Tests: @unchecked Sendable {
  typealias Owner = BackendNativeSigningOwner

  @Test func configuredRootsIncludeNonSearchListIdentitiesAndProfiles() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let roots = try await f.owner.arrivalConfiguredRoots()
    #expect(Set(roots.keychains) == Set([f.source, f.external]))
    let found = try await f.owner.discover()
    #expect(Set(found.candidates.map(\.file)) == Set([f.source, f.external]))
    #expect(found.waiting.isEmpty)
    #expect(f.native.read { $0.searchListReads } == 0)
    let profiles = try await f.owner.arrivalDiscoverProvisioning()
    #expect(Set(profiles.files) == Set(f.profileFiles))
    #expect(profiles.waiting.isEmpty)
  }

  @Test func pathAndCertificateExclusionsApplyBeforeNativeCapture() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    f.store.change {
      $0.excludedPaths = [f.external]
      $0.excludedHashes = [BackendArrivalSigning.hash(f.leaf)]
    }
    let found = try await f.owner.discover()
    #expect(found.candidates.isEmpty)
    #expect(found.waiting.isEmpty)
    #expect(!f.native.read { $0.enumerated }.contains(try f.paths.project(f.external)))
    #expect(f.native.read { $0.exports } == 0)
  }

  @Test func provisioningSubtreeExclusionUsesTheRetainedS5Ports() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    f.store.change { $0.excludedPaths = [f.customProfiles] }
    let ports = await f.owner.arrivalProvisioningPorts()
    let found = try await ports.capture.discover()
    #expect(Set(found.files) == Set(f.profileFiles.dropLast()))
    #expect(found.waiting.isEmpty)
  }

  @Test(arguments: [false, true])
  func incompleteAndFailedRootsNeverBecomeCompleteZero(throwsFromOwner: Bool) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    f.store.change {
      $0.complete = false
      $0.failRoots = throwsFromOwner
    }
    await #expect(throws: (any Error).self) { try await f.owner.arrivalConfiguredRoots() }
    #expect(f.native.read { $0.enumerated }.isEmpty)
  }

  @Test func explicitTrueZeroDoesNotConsultAnAmbientSearchList() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    f.store.change { $0.zero = true }
    let found = try await f.owner.discover()
    #expect(found.candidates.isEmpty && found.waiting.isEmpty)
    #expect(f.native.read { $0.searchListReads } == 0)
    #expect(f.native.read { $0.enumerated }.isEmpty)
  }

  @Test func failedKeychainReadKeepsKnownCatalogAndOtherReadableRoots() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let failedSource = try f.paths.project(f.source)
    f.native.change { $0.failedSource = failedSource }
    let found = try await f.owner.discover()
    #expect(found.waiting.count == 1)
    #expect(found.candidates.contains { $0.file == f.external })
    #expect(!found.candidates.contains { $0.file == f.source })
    let known = try f.record()
    let snapshot = await BackendArrivalSigning.capture(known: [known], keyEpoch: 1, ports: await f.owner.signingPorts().capture)
    #expect(snapshot.records.contains(known))
    #expect(!snapshot.complete)
  }

  @Test func currentMappingIsRecheckedAfterNativeEnumeration() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    f.native.change { $0.afterEnumeration = { f.store.change { $0.mappingCurrent = false } } }
    let found = try await f.owner.discover()
    #expect(found.candidates.isEmpty)
    #expect(!found.waiting.isEmpty)
    #expect(f.native.read { $0.exports } == 0)
  }

  @Test(arguments: ["1.3.6.1.5.5.7.3.1", "1.3.6.1.5.5.7.3.2", "none"])
  func nativePurposeClassifierKeepsTLSAndUnknownPortable(eku: String) throws {
    let certificate = try Self.certificate(serial: 7, eku: eku == "none" ? nil : eku)
    #expect(try Owner.SecurityOperations.classify(certificateDER: certificate) == .unclassifiedIdentity)
  }

  @Test func failedTrustDoesNotEraseCodeSigningPurpose() throws {
    // Deliberately expired certificate; classification is independent of trust evaluation.
    let certificate = try Self.certificate(serial: 8, eku: "1.3.6.1.5.5.7.3.3", expired: true)
    #expect(try Owner.SecurityOperations.classify(certificateDER: certificate) == .codeSigning)
    #expect(throws: Owner.Failure.verification) {
      try Owner.SecurityOperations.classify(certificateDER: Data([0x30, 0x80, 0]))
    }
  }

  @Test func unknownPurposeTravelsAsUnchangedProtectedKeyFile() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    try f.setUnknown()
    let found = try await f.owner.discover()
    #expect(found.waiting.isEmpty)
    #expect(!found.candidates.contains { $0.file == f.source })
    let record = try #require(try f.protected.record)
    let copy = try JSONDecoder().decode(Owner.ProtectedIdentityCopy.self, from: f.store.open(record.sealed))
    #expect(copy.certificateDER == f.leaf)
    #expect(copy.chainDER == f.chain)
    let inspection = try f.native.inspectExport(copy.pkcs12, password: copy.password)
    #expect(inspection.identityCertificateDER == [f.leaf])
    #expect(inspection.chainDER == f.chain)
    #expect(record.location.category == .file && record.location.format == .bytes)
    #expect(record.location.file.anchor == .deck)
    #expect(f.native.read { $0.externalMutations }.isEmpty)
  }

  @Test func unchangedProtectedCopyReusesDurableOriginalAndExportBytes() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    try f.setUnknown()
    _ = try await f.owner.discover()
    let first = try #require(try f.protected.record)
    let bytes = try f.store.open(first.sealed)
    _ = try await f.owner.discover()
    #expect(try f.protected.record == first)
    #expect(try f.store.open(first.sealed) == bytes)
    #expect(f.protected.admissions == 1)
    #expect(f.native.read { $0.exports } == 1)
  }

  @Test func absentProtectedOwnerWaitsWithoutDroppingOtherIdentities() async throws {
    let f = try Fixture(protect: false)
    defer { f.cleanup() }
    try f.setUnknown()
    let result = try await f.owner.discover()
    #expect(result.waiting.count == 1)
    #expect(result.candidates.contains { $0.file == f.external })
    #expect(f.native.read { $0.exports } == 0)
  }

  @Test(arguments: [ProtectedKeeper.Corruption.material, .destination])
  func protectedAdmissionRejectsWrongActualReceipt(corruption: ProtectedKeeper.Corruption) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    try f.setUnknown()
    f.protected.corruption = corruption
    await #expect(throws: (any Error).self) { try await f.owner.arrivalProtectIdentity(f.protectedIdentity) }
    #expect(f.native.read { $0.externalMutations }.isEmpty)
  }

  @Test(arguments: [Owner.Purpose.appIdentity, .deviceIdentity, .machineIdentity])
  func explicitOwningClassificationRemainsExcluded(purpose: Owner.Purpose) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let path = try f.paths.project(f.source)
    f.native.change { state in
      state.sources[path] = [.init(source: path,
        certificateDER: f.leaf, chainDER: f.chain, purpose: purpose)]
    }
    let result = try await f.owner.discover()
    #expect(!result.candidates.contains { $0.file == f.source })
    #expect(f.protected.admissions == 0)
    #expect(f.native.read { $0.exports } == 0)
  }

  @Test func independentlyInspectedExportRejectsWrongLeaf() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    f.native.change { $0.wrongExportLeaf = f.otherLeaf }
    await #expect(throws: Owner.Failure.verification) { try await f.owner.export(f.candidate) }
    #expect(f.native.read { $0.externalMutations }.isEmpty)
  }

  @Test func singleCertificateIdentityExportsWithoutMachineBoundReclassification() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    // The self-signed synthetic leaf is a complete one-certificate case; the native port's
    // inspection is independently decoded, rather than a supplied hash being echoed.
    let single = try Self.certificate(serial: 12, eku: "1.3.6.1.5.5.7.3.3")
    let path = try f.paths.project(f.source)
    f.native.change { $0.sources[path] = [.init(source: path, certificateDER: single, chainDER: [single], purpose: .codeSigning)] }
    let candidate = BackendArrivalSigning.Candidate(file: f.source, kind: .signingIdentity,
      certificateSha256: BackendArrivalSigning.hash(single))
    let exported = try await f.owner.export(candidate)
    let password = try #require(exported.password)
    let inspected = try f.native.inspectExport(exported.bytes, password: password)
    #expect(inspected.chainDER == [single])
  }

  @Test func renewedChainBehindSameLeafExportsNewVerifiedMaterial() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let first = try await f.owner.export(f.candidate)
    let record = try f.record(exported: first)
    try await f.custody.retain(.signing(record))
    let renewed = try Self.certificate(serial: 22, eku: nil, subject: "Issuer", keyByte: 2)
    let path = try f.paths.project(f.source)
    f.native.change { $0.sources[path] = [.init(source: path, certificateDER: f.leaf,
      chainDER: [f.leaf, renewed], purpose: .codeSigning)] }
    let next = try await f.owner.export(f.candidate)
    #expect(next.certificateDER == first.certificateDER)
    #expect(next.bytes != first.bytes)
    let password = try #require(next.password)
    let inspected = try f.native.inspectExport(next.bytes, password: password)
    #expect(inspected.chainDER == [f.leaf, renewed])
    // Native export does not invent an original. G41/G77 own the actual revision adoption.
    #expect(try await f.custody.knownSigning(f.candidate)?.identity == record.identity)
  }

  @Test func canonicalOriginalCanBeRecapturedFromOnlyTheManagedCopy() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let original = try f.record()
    try await f.custody.retain(.signing(original))
    try f.installNativeCopy()
    let managed = try f.paths.project(BackendArrivalSigning.managedKeychain())
    f.native.change { $0.sources[managed] = [.init(source: managed, certificateDER: f.leaf,
      chainDER: f.chain, purpose: .codeSigning)] }
    f.store.change { $0.zero = true }
    let discovery = try await f.owner.discover()
    #expect(discovery.candidates == [original.candidate])
    let exported = try await f.owner.export(original.candidate)
    #expect(exported.bytes == (try f.store.open(original.sealed)))
    #expect(f.native.read { $0.exports } == 0)
    #expect(try await f.custody.knownSigning(original.candidate)?.identity == original.identity)
  }

  @Test func unchangedChainReusesExactRetainedPKCS12WithoutNewSalt() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let first = try await f.owner.export(f.candidate)
    try await f.custody.retain(.signing(try f.record(exported: first)))
    let next = try await f.owner.export(f.candidate)
    #expect(next.bytes == first.bytes && next.password == first.password)
    #expect(f.native.read { $0.exports } == 1)
  }

  @Test(arguments: ["login.keychain-db", "System.keychain", "external.keychain-db"])
  func everywhereRemovesOnlyManagedCopy(sourceName: String) async throws {
    let f = try Fixture(sourceName: sourceName)
    defer { f.cleanup() }
    let record = try f.record()
    try await f.prepareManaged(record)
    let sourceBytes = try Data(contentsOf: URL(fileURLWithPath: f.paths.project(f.source)))
    let remove = try await f.owner.removal(record)
    try f.custody.withMutation(value: nil, operation: remove)
    #expect(f.native.read { $0.removals } == [try f.paths.project(BackendArrivalSigning.managedKeychain())])
    #expect(f.native.read { $0.externalMutations }.isEmpty)
    #expect(try Data(contentsOf: URL(fileURLWithPath: f.paths.project(f.source))) == sourceBytes)
    let source = try f.paths.project(f.source)
    #expect(f.native.read { $0.sources[source]?.count } == 1)
  }

  @Test func missingManagedCopyDoesNotRequireExternalRemovalOrPasswordCreation() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let remove = try await f.owner.removal(f.record())
    try remove()
    #expect(f.native.read { $0.removals }.isEmpty)
    #expect(f.native.read { $0.passwords } == 0)
  }

  @Test(arguments: ["/Library/Keychains/System.keychain", "/tmp/login.keychain-db", "/tmp/Signing/arrival-signing.keychain-db"])
  func nativeMutationsRejectEveryUnboundDestination(path: String) throws {
    let operations = Owner.SecurityOperations()
    #expect(throws: Owner.Failure.unsafePath) { try operations.unlock(at: path, password: Data([1])) }
    #expect(throws: Owner.Failure.unsafePath) { try operations.remove(certificateDER: Data([1]), identity: true, at: path) }
    #expect(throws: Owner.Failure.unsafePath) { try operations.addCertificate(Data([1]), at: path) }
    #expect(throws: Owner.Failure.unsafePath) { try operations.importIdentity(Data([1]), at: path, password: Data([1])) }
  }

  @Test func interruptedWriteDistinguishesNeverInvokedFromWrittenThenHandDeleted() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let attempt = try await f.attempt()
    #expect(try await f.owner.arrivalSettleWrite(attempt, evidence: .notInvoked) == .notWritten)
    guard case .signing(let record) = attempt.value else { throw Owner.Failure.verification }
    let placed = await BackendArrivalSigning.importIdentity(record, ports: await f.owner.signingPorts().place)
    #expect(placed.outcome == .applied)
    let receipt = Owner.WriteReceipt(attempt: attempt)
    try FileManager.default.removeItem(atPath: f.paths.project(attempt.destination))
    #expect(try await f.owner.arrivalSettleWrite(attempt, evidence: .committed(receipt)) == .handDeleted)
    #expect(f.native.read { $0.imports } == 1)
  }

  @Test func absentReceiptAndAbsentIdentityStayUncertain() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let attempt = try await f.attempt()
    await #expect(throws: Owner.Failure.unavailable(.placementSettlement)) {
      try await f.owner.arrivalSettleWrite(attempt, evidence: .uncertain)
    }
    #expect(try await f.custody.notHere().isEmpty)
  }

  @Test func existingNativeAssociationMustBeIndependentlyVerifiedDuringSettlement() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let attempt = try await f.attempt()
    try f.installNativeCopy()
    #expect(try await f.owner.arrivalSettleWrite(attempt, evidence: .uncertain) == .present)
    let destination = try f.paths.project(BackendArrivalSigning.managedKeychain())
    f.native.change { $0.items[destination] = .init(
      certificateDER: [f.otherLeaf], identityCertificateDER: [f.leaf]) }
    await #expect(throws: Owner.Failure.verification) { try await f.owner.arrivalSettleWrite(attempt, evidence: .uncertain) }
  }

  @Test(arguments: ["account", "request", "original", "destination"])
  func settlementReceiptIsBoundToExactAccountAttemptAndOriginal(changed: String) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let attempt = try await f.attempt()
    let otherRecord = try f.record(version: UUID().uuidString.lowercased())
    let wrong = Owner.WriteAttempt(requestId: changed == "request" ? UUID().uuidString : attempt.requestId,
      subjectHash: changed == "account" ? String(repeating: "b", count: 64) : attempt.subjectHash,
      value: changed == "original" ? .signing(otherRecord) : attempt.value,
      destination: changed == "destination" ? f.source : attempt.destination)
    await #expect(throws: Owner.Failure.verification) {
      try await f.owner.arrivalSettleWrite(attempt, evidence: .committed(.init(attempt: wrong)))
    }
    #expect(f.native.read { $0.inspections } == 0)
  }

  @Test(arguments: [false, true])
  func bothCancellationFencesAreCheckedInsideFinalSettlement(attachment: Bool) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let attempt = try await f.attempt()
    f.store.change { $0.cancelAtWrite = attachment ? .attachment : .account }
    await #expect(throws: CancellationError.self) {
      try await f.owner.arrivalSettleWrite(attempt, evidence: .committed(.init(attempt: attempt)))
    }
    #expect(f.native.read { $0.inspections } == 0)
  }

  @Test func legacyCustodyCannotClaimSuccessfulEmptyRecovery() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    await #expect(throws: Owner.Failure.unavailable(.placementSettlement)) { try await f.owner.arrivalRecoverWrites() }
    #expect(f.native.read { $0.imports } == 0)
  }

  @Test(arguments: [false, true])
  func offOrAbsentCustodyNeverInvokesNativePlacement(absent: Bool) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let owner: Owner
    if absent {
      owner = try Owner(paths: f.paths, operations: f.native, access: f.access)
    } else {
      f.store.change { $0.enabled = false }
      owner = f.owner
    }
    let result = await BackendArrivalSigning.importIdentity(try f.record(), ports: await owner.signingPorts().place)
    #expect(result.outcome == (absent ? .waiting : .suppressed))
    #expect(f.native.read { $0.imports } == 0)
    #expect(f.native.read { $0.creations } == 0)
  }

  @Test func accountCancellationDoesNotPreventExactOwnedStageDrain() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    try await f.custody.prepareWriter()
    let ports = await f.owner.signingPorts()
    let first = try await ports.place.stage(Data([3, 4]))
    let second = try await ports.place.stage(Data([5, 6]))
    let firstPath = try f.paths.project(first.file)
    let secondPath = try f.paths.project(second.file)
    f.account.invalidate()
    try await ports.place.discard(first)
    #expect(!FileManager.default.fileExists(atPath: firstPath))
    #expect(FileManager.default.fileExists(atPath: secondPath))
    try await ports.place.discard(second)
    #expect(!FileManager.default.fileExists(atPath: secondPath))
  }

  @Test(arguments: ["contents", "open", "groups", "restore"])
  func aiBinRefusalPrecedesAllSigningOwnerAndHistoryAccess(operation: String) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let touched = Counter()
    let policy = BackendArrivalW8Delete(subject: Fixture.subject, deviceId: Fixture.device, lifetime: f.account, ports: .init(
      check: {}, syncEnabled: { _ in true }, mark: { _, _ in nil }, target: { _ in nil },
      owners: {
        touched.increment()
        return ["arrival-native-signing": f.custody]
      },
      manuals: {
        touched.increment()
        return [try await f.owner.manualAccess()]
      },
      history: { _, _ in
        touched.increment()
        throw Owner.Failure.verification
      },
      publish: { _, _ in
        touched.increment()
        throw Owner.Failure.verification
      },
      sourceChanged: { _ in }, macName: { _ in "Synthetic Mac" }))
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) {
      switch operation {
      case "contents": _ = try await policy.contents(allowBin: false)
      case "open": _ = try await policy.open("synthetic", version: nil, allowBin: false)
      case "groups": _ = try await policy.retainedGroups(projectId: nil, allowBin: false)
      default: _ = try await policy.putBack("synthetic", projectId: nil, allowBin: false)
      }
    }
    #expect(touched.value == 0)
  }

  @Test func activeS5ImportUsesActualCustodyAndOnlyItsNativeDestination() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let record = try f.record()
    let ports = await f.owner.signingPorts()
    let first = await BackendArrivalSigning.importIdentity(record, ports: ports.place)
    #expect(first.outcome == .applied)
    let replay = await BackendArrivalSigning.importIdentity(record, ports: ports.place)
    #expect(replay.outcome == .alreadyPresent)
    #expect(f.native.read { $0.imports } == 1)
    #expect(f.native.read { $0.externalMutations }.isEmpty)
    #expect(try await f.custody.knownSigning(f.candidate) == record)
  }

  @Test func optedOutProtectedIdentitiesDoNotExportSealOrAdmit() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    try f.setUnknown()
    f.store.change { $0.enabled = false }
    let found = try await f.owner.discover()
    #expect(found.waiting.isEmpty)
    #expect(f.protected.admissions == 0)
    #expect(f.native.read { $0.exports } == 0)
    #expect(try f.protected.record == nil)
  }

  @Test func disabledAccountGatePrecedesConfiguredAndNativeReads() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let owner = try Owner(paths: f.paths, operations: f.native, configuredRoots: .init(keychains: [f.source], complete: true),
      access: .init(seal: { _ in
          Issue.record("Gate leaked to raw seal")
          throw Owner.Failure.verification
        },
        open: { _ in
          Issue.record("Gate leaked to raw open")
          throw Owner.Failure.verification
        },
        check: { throw ArrivalFailure.unavailable },
        capture: { _ in
          Issue.record("Gate leaked to file capture")
          throw Owner.Failure.verification
        }))
    await #expect(throws: ArrivalFailure.unavailable) { try await owner.arrivalConfiguredRoots() }
    #expect(f.native.read { $0.enumerated }.isEmpty)
    #expect(f.native.read { $0.exports } == 0)
  }

  @Test(arguments: [false, true])
  func protectedCopyChecksBothFencesAtItsActualFinalKeeperWrite(attachment: Bool) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    try f.setUnknown()
    f.protected.beforeRetain = {
      if attachment { f.attachment.invalidate() }
      else { f.account.invalidate() }
    }
    await #expect(throws: CancellationError.self) { try await f.owner.arrivalProtectIdentity(f.protectedIdentity) }
    #expect(try f.protected.record == nil)
    #expect(f.protected.admissions == 0)
  }

  @Test func protectedSourceIsRecheckedInTheReceivingKeeperCommit() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    try f.setUnknown()
    let source = try f.paths.project(f.source)
    f.protected.beforeRetain = { f.native.change { $0.sources[source] = [] } }
    await #expect(throws: Owner.Failure.changed) { try await f.owner.arrivalProtectIdentity(f.protectedIdentity) }
    #expect(try f.protected.record == nil)
    #expect(f.protected.admissions == 0)
  }

  @Test func asyncReservationUsesG02AndReleasesOnThrownWork() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let writer = Owner.FileWriter(files: f.files, sourceId: "arrival-native-signing", binding: f.binding, lifetime: f.account)
    let owner = try Owner(paths: f.paths, operations: f.native, custody: f.custody, fileWriter: writer, access: f.access)
    let commits = Counter()
    await #expect(throws: Owner.Failure.io) {
      try await owner.withReservation { () async throws -> Void in
        let committed = try Owner.arrivalWithWriterCommit(writer: writer) { commits.increment() }
        #expect(committed)
        throw Owner.Failure.io
      }
    }
    #expect(commits.value == 1)
    // This reacquisition is real authority/OS exclusion, not a process-local busy flag.
    let again = try await f.files.reserveArrivalOwner(sourceId: "arrival-native-signing", entry: nil, lifetime: f.account)
    try again.withCommit { commits.increment() }
    await again.release()
    #expect(commits.value == 2)
  }

  @Test func unreservedScopeDoesNotClaimFinalWriterAuthority() throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let writer = Owner.FileWriter(files: f.files, sourceId: "arrival-native-signing", binding: f.binding, lifetime: f.account)
    let committed = try Owner.arrivalWithWriterCommit(writer: writer) { Issue.record("Unreserved operation ran") }
    #expect(!committed)
  }

  @Test(arguments: [false, true])
  func unrelatedWriterCannotBorrowAnInheritedReservation(wrongAccount: Bool) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let writer = Owner.FileWriter(files: f.files, sourceId: "arrival-native-signing", binding: f.binding, lifetime: f.account)
    let wrong = Owner.FileWriter(files: f.files, sourceId: wrongAccount ? writer.sourceId : "another-owner",
      binding: f.binding, lifetime: wrongAccount ? CloudArrivalWriteLifetime() : f.account)
    let owner = try Owner(paths: f.paths, operations: f.native, custody: f.custody, fileWriter: writer, access: f.access)
    try await owner.withReservation {
      #expect(throws: Owner.Failure.changed) {
        try Owner.arrivalWithWriterCommit(writer: wrong) { Issue.record("A different writer acquired this reservation") }
      }
    }
  }

  enum FactoryGate: CaseIterable, Equatable, Sendable { case off, free, absentOwner, legacyBinding }

  @Test(arguments: FactoryGate.allCases)
  @MainActor func realFactoryKeepsNativeOwnerInertWhenUnavailable(gate: FactoryGate) async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let resolved = Counter()
    let unlocked = Counter()
    let attachment = try await NativeArrivalW3KeysFactory.make(enabled: gate != .off,
      entitled: gate != .free, ownersAvailable: gate != .absentOwner, resolve: {
        resolved.increment()
        // A legacy supplier returns no binding. It does not claim a complete zero source.
        return nil
      }, lifetime: f.account, check: { try f.account.check() }, unlock: {
        unlocked.increment()
        throw Owner.Failure.verification
      }, changed: { Issue.record("An inert attachment emitted a source event") })
    try await attachment.start()
    try await attachment.beforeLocalSession()
    await attachment.stop()
    #expect(resolved.value == (gate == .legacyBinding ? 1 : 0))
    #expect(unlocked.value == 0)
    #expect(attachment.source == nil && attachment.sourceKinds.isEmpty)
    #expect(f.native.read { $0.enumerated }.isEmpty)
    #expect(f.native.read { $0.creations } == 0)
  }

  final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
  }

  final class Fixture: @unchecked Sendable {
    static let subject = String(repeating: "a", count: 64)
    static let device = "10000000-0000-4000-8000-000000000040"
    static let recordID = "20000000-0000-4000-8000-000000000040"
    static let versionID = "30000000-0000-4000-8000-000000000040"
    let root: URL
    let paths: BackendArrivalPaths
    let source: PortablePath
    let external: PortablePath
    let customProfiles: PortablePath
    let profileFiles: [PortablePath]
    let leaf: Data
    let otherLeaf: Data
    let chain: [Data]
    let native: Native
    let store: Store
    let protected: ProtectedKeeper
    let account: CloudArrivalWriteLifetime
    let attachment: CloudArrivalWriteLifetime
    let custody: BackendArrivalB4SigningCustody
    let owner: Owner
    let access: Owner.Access
    let files: BackendArrivalB1FileAuthority
    let binding: BackendArrivalB1FileAuthority.Binding

    init(protect: Bool = true, sourceName: String = "login.keychain-db") throws {
      root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-g40-" + UUID().uuidString)
      let home = root.appendingPathComponent("home")
      let deck = root.appendingPathComponent("deck")
      for directory in [home, deck] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      }
      let store = Store(root: root)
      self.store = store
      paths = try BackendArrivalPaths(anchors: [
        .init(identity: PortablePath(anchor: .home), localPath: home.path),
        .init(identity: PortablePath(anchor: .deck), localPath: deck.path)
      ], caseInsensitive: false, validateCurrent: { try store.checkMapping() })
      let paths = paths
      source = try PortablePath(anchor: .home, segments: ["Keychains", sourceName])
      external = try PortablePath(anchor: .home, segments: ["Configured", "not-in-search-list.keychain-db"])
      customProfiles = try PortablePath(anchor: .home, segments: ["Configured", "Profiles"])
      let source = source
      let external = external
      let customProfiles = customProfiles
      for file in [source, external] {
        let local = URL(fileURLWithPath: try paths.project(file))
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("synthetic-source-database-never-exported".utf8).write(to: local)
      }
      profileFiles = try (BackendArrivalProvisioning.conventionalRoots() + [customProfiles]).enumerated().map { index, directory in
        let file = try PortablePath(anchor: directory.anchor, segments: directory.segments + ["profile-\(index).mobileprovision"])
        let local = URL(fileURLWithPath: try paths.project(file))
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0x30, UInt8(index), 0xff]).write(to: local)
        return file
      }
      leaf = try ArrivalG40Tests.certificate(serial: 10, eku: "1.3.6.1.5.5.7.3.3", issuer: "Issuer", issuerKeyByte: 2)
      otherLeaf = try ArrivalG40Tests.certificate(serial: 11, eku: "1.3.6.1.5.5.7.3.3")
      chain = [leaf, try ArrivalG40Tests.certificate(serial: 20, eku: nil, subject: "Issuer", keyByte: 2)]
      let native = Native()
      self.native = native
      let leaf = leaf
      let otherLeaf = otherLeaf
      let chain = chain
      let sourcePath = try paths.project(source)
      let externalPath = try paths.project(external)
      native.change { $0.sources = [sourcePath: [.init(source: sourcePath, certificateDER: leaf, chainDER: chain, purpose: .codeSigning)],
        externalPath: [.init(source: externalPath, certificateDER: otherLeaf, chainDER: [otherLeaf], purpose: .codeSigning)]] }
      let account = CloudArrivalWriteLifetime()
      let attachment = CloudArrivalWriteLifetime()
      self.account = account
      self.attachment = attachment
      let gate = BackendArrivalB1FileAuthority.Exclusion()
      let binding = BackendArrivalB1FileAuthority.Binding(roots: [home, deck], exclusion: gate,
        account: account, attachment: attachment, check: { try store.checkMapping() })
      self.binding = binding
      let files = BackendArrivalB1FileAuthority(locks: .init(directory: root.appendingPathComponent("writer-locks")),
        source: { id in
          guard id == "arrival-native-signing" else { throw Owner.Failure.verification }
          return binding
        },
        destination: { _, _ in binding }, repository: { _, _ in throw Owner.Failure.verification })
      self.files = files
      let check: @Sendable () async throws -> Void = {
        try account.check()
        try attachment.check()
      }
      access = .init(seal: { try store.seal($0) }, open: { try store.open($0) }, check: check,
        capture: { try files.withCapture(sourceId: "arrival-native-signing", operation: $0) })
      let custody = BackendArrivalB4SigningCustody(environment: .init(device: Self.device, deviceName: "Synthetic Mac", paths: paths,
        pointer: .init(read: { try store.pointer() }, write: { try store.writePointer($0) }),
        seal: { try store.seal($0) }, open: { try store.open($0) }, check: check,
        enabled: { store.read { $0.enabled } }, writer: { _, _, operation in
          switch store.read({ $0.cancelAtWrite }) {
          case .account: account.invalidate()
          case .attachment: attachment.invalidate()
          case nil: break
          }
          try files.withCapture(sourceId: "arrival-native-signing", operation: operation)
        }, configuredRoots: {
          if store.read({ $0.failRoots }) { throw Owner.Failure.io }
          return .init(keychains: store.read({ $0.zero }) ? [] : [source, external], provisioning: [customProfiles],
            excludedCertificateHashes: store.read { $0.excludedHashes }, complete: store.read { $0.complete },
            excludedPaths: store.read { $0.excludedPaths }, checkCurrent: { try store.checkMapping() })
        }, serviceTime: { 1_000_000 }))
      self.custody = custody
      let protected = ProtectedKeeper(store: store, account: account, attachment: attachment)
      self.protected = protected
      owner = try Owner(paths: paths, operations: native, custody: custody,
        protectedKeyFiles: protect ? protected : nil, subjectHash: Self.subject, access: access)
      try custody.bindNativeOwner(owner)
    }

    func cleanup() {
      do { try FileManager.default.removeItem(at: root) }
      catch { Issue.record("Synthetic scratch cleanup failed: \(error)") }
    }
    var candidate: BackendArrivalSigning.Candidate { .init(file: source, kind: .signingIdentity, certificateSha256: BackendArrivalSigning.hash(leaf)) }
    var protectedIdentity: Owner.ProtectedIdentity { .init(file: source, certificateSha256: BackendArrivalSigning.hash(leaf)) }
    func setUnknown() throws {
      let path = try paths.project(source)
      native.change { $0.sources[path] = [.init(source: path, certificateDER: leaf, chainDER: chain, purpose: .unclassifiedIdentity)] }
    }
    func record(exported: BackendArrivalSigning.Exported? = nil, version: String = Fixture.versionID) throws -> BackendArrivalSigning.Record {
      let password = Data("synthetic-import-password".utf8)
      let bytes = try exported?.bytes ?? native.archive(leaf: leaf, chain: chain, password: password)
      return try .init(identity: .init(recordId: Self.recordID, versionId: version, parents: [], originDeviceId: Self.device, modifiedAt: 100),
        file: source, kind: .signingIdentity, sealed: store.seal(bytes), password: store.seal(exported?.password ?? password),
        certificateSha256: BackendArrivalSigning.hash(leaf),
        certificateSha1: Insecure.SHA1.hash(data: leaf).map { String(format: "%02x", $0) }.joined(), keyEpoch: 1)
    }
    func installNativeCopy() throws {
      let destination = try paths.project(BackendArrivalSigning.managedKeychain())
      try FileManager.default.createDirectory(at: URL(fileURLWithPath: destination).deletingLastPathComponent(),
        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try Data([0]).write(to: URL(fileURLWithPath: destination))
      guard chmod(destination, 0o600) == 0 else { throw Owner.Failure.io }
      native.change { $0.items[destination] = .init(certificateDER: chain, identityCertificateDER: [leaf]) }
    }
    func prepareManaged(_ record: BackendArrivalSigning.Record) async throws {
      try await custody.retain(.signing(record))
      _ = try await custody.managedPassword(createIfMissing: true, generate: native.randomPassword)
      try installNativeCopy()
      try await custody.prepareWriter()
    }
    func attempt() async throws -> Owner.WriteAttempt {
      let record = try record()
      try await custody.retain(.signing(record))
      let destination = try BackendArrivalSigning.managedKeychain()
      try FileManager.default.createDirectory(at: URL(fileURLWithPath: paths.project(destination)).deletingLastPathComponent(),
        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      return .init(requestId: UUID().uuidString.lowercased(), subjectHash: Self.subject, value: .signing(record), destination: destination)
    }
  }

  final class Store: @unchecked Sendable {
    enum Cancellation { case account, attachment }
    struct State {
      var enabled = true
      var complete = true
      var failRoots = false
      var zero = false
      var mappingCurrent = true
      var excludedPaths: Set<PortablePath> = []
      var excludedHashes: Set<String> = []
      var cancelAtWrite: Cancellation?
    }
    private let lock = NSLock()
    private var state = State()
    let root: URL
    init(root: URL) { self.root = root }
    func change(_ operation: (inout State) -> Void) { lock.withLock { operation(&state) } }
    func read<T>(_ operation: (State) -> T) -> T { lock.withLock { operation(state) } }
    func checkMapping() throws {
      guard read({ $0.mappingCurrent }) else { throw Owner.Failure.changed }
    }
    func seal(_ bytes: Data) throws -> BackendArrivalKeys.Sealed {
      let reference = UUID().uuidString.lowercased()
      let url = root.appendingPathComponent(reference + ".synthetic-sealed")
      try bytes.write(to: url, options: .atomic)
      guard chmod(url.path, 0o600) == 0 else { throw Owner.Failure.io }
      return .init(reference: reference, rawBytes: Int64(bytes.count), rawSha256: BackendArrivalSigning.hash(bytes))
    }
    func open(_ material: BackendArrivalKeys.Sealed) throws -> Data {
      guard UUID(uuidString: material.reference) != nil else { throw Owner.Failure.verification }
      let bytes = try Data(contentsOf: root.appendingPathComponent(material.reference + ".synthetic-sealed"))
      guard Int64(bytes.count) == material.rawBytes, BackendArrivalSigning.hash(bytes) == material.rawSha256 else { throw Owner.Failure.verification }
      return bytes
    }
    func pointer() throws -> Data? {
      let url = root.appendingPathComponent("synthetic-protected-pointer")
      guard FileManager.default.fileExists(atPath: url.path) else { return nil }
      return try Data(contentsOf: url)
    }
    func writePointer(_ bytes: Data) throws {
      let url = root.appendingPathComponent("synthetic-protected-pointer")
      try bytes.write(to: url, options: .atomic)
      guard chmod(url.path, 0o600) == 0 else { throw Owner.Failure.io }
    }
  }

  /// A g54 adapter double only. The persisted record belongs to this scratch keeper, while
  /// the real native signing custody above is always BackendArrivalB4SigningCustody.
  final class ProtectedKeeper: Owner.ProtectedKeyFileCustody, @unchecked Sendable {
    enum Corruption: Equatable, Sendable { case material, destination }
    private let lock = NSLock()
    private var count = 0
    private var damage: Corruption?
    private var beforeCommit: (@Sendable () -> Void)?
    let store: Store
    let account: CloudArrivalWriteLifetime
    let attachment: CloudArrivalWriteLifetime
    init(store: Store, account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime) {
      self.store = store
      self.account = account
      self.attachment = attachment
    }
    var admissions: Int { lock.withLock { count } }
    var beforeRetain: (@Sendable () -> Void)? {
      get { lock.withLock { beforeCommit } }
      set { lock.withLock { beforeCommit = newValue } }
    }
    var corruption: Corruption? {
      get { lock.withLock { damage } }
      set { lock.withLock { damage = newValue } }
    }
    var record: BackendArrivalKeys.Record? {
      get throws {
        let url = store.root.appendingPathComponent("synthetic-key-file-record")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(BackendArrivalKeys.Record.self, from: Data(contentsOf: url))
      }
    }
    func admission(_ identity: Owner.ProtectedIdentity) async throws -> BackendArrivalKeys.Admission {
      try account.check()
      try attachment.check()
      return store.read { $0.enabled } ? .active : .keepPublished
    }
    func known(_ identity: Owner.ProtectedIdentity) async throws -> BackendArrivalKeys.Record? {
      try account.check()
      try attachment.check()
      return try record
    }
    func retain(_ identity: Owner.ProtectedIdentity, material: BackendArrivalKeys.Sealed,
      expecting: BackendArrivalKeys.Identity?, verifySource: @escaping @Sendable () throws -> Void) async throws -> BackendArrivalKeys.Record {
      let previous = try record
      let id = previous?.identity.recordId ?? UUID().uuidString.lowercased()
      let location: PortablePath
      if corruption == .destination { location = identity.file }
      else { location = try PortablePath(anchor: .deck, segments: ["Signing", "Protected", id + ".keyfile"]) }
      let retained: BackendArrivalKeys.Sealed
      if corruption == .material { retained = try store.seal(Data("another synthetic account's material".utf8)) }
      else { retained = material }
      let record = BackendArrivalKeys.Record(identity: .init(recordId: id, versionId: UUID().uuidString.lowercased(),
        parents: previous.map { [$0.identity.versionId] } ?? [], originDeviceId: Fixture.device, modifiedAt: 100),
        location: .init(file: location), sealed: retained, keyEpoch: 1)
      let bytes = try CloudWire.canonical(record)
      beforeRetain?()
      try account.withMutation {
        try attachment.withMutation {
          guard store.read({ $0.enabled }), try self.record?.identity == expecting else { throw Owner.Failure.changed }
          try verifySource()
          try bytes.write(to: store.root.appendingPathComponent("synthetic-key-file-record"), options: .atomic)
          lock.withLock { count += 1 }
        }
      }
      return record
    }
  }

  final class Native: Owner.Operations, @unchecked Sendable {
    struct Archive: Codable {
      let leaf: Data
      let chain: [Data]
      let passwordHash: String
    }
    struct State {
      var sources: [String: [Owner.LogicalIdentity]] = [:]
      var items: [String: Owner.Inspection] = [:]
      var enumerated: [String] = []
      var externalMutations: [String] = []
      var removals: [String] = []
      var searchListReads = 0
      var exports = 0
      var passwords = 0
      var imports = 0
      var inspections = 0
      var creations = 0
      var failedSource: String?
      var wrongExportLeaf: Data?
      var afterEnumeration: (@Sendable () -> Void)?
    }
    private let lock = NSLock()
    private var state = State()
    func change(_ operation: (inout State) -> Void) { lock.withLock { operation(&state) } }
    func read<T>(_ operation: (State) -> T) -> T { lock.withLock { operation(state) } }
    func sourceKeychains() -> [String] {
      lock.withLock { state.searchListReads += 1 }
      return ["/not-authoritative/ambient.keychain-db"]
    }
    func identities(in source: String) throws -> [Owner.LogicalIdentity] {
      let result: ([Owner.LogicalIdentity], (@Sendable () -> Void)?) = try lock.withLock {
        state.enumerated.append(source)
        if state.failedSource == source { throw Owner.Failure.io }
        return (state.sources[source] ?? [], state.afterEnumeration)
      }
      result.1?()
      return result.0
    }
    func archive(leaf: Data, chain: [Data], password: Data) throws -> Data {
      try CloudWire.canonical(Archive(leaf: leaf, chain: chain, passwordHash: BackendArrivalSigning.hash(password)))
    }
    func export(_ identity: Owner.LogicalIdentity, password: Data) throws -> Data {
      let leaf: Data = lock.withLock {
        state.exports += 1
        return state.wrongExportLeaf ?? identity.certificateDER
      }
      return try archive(leaf: leaf, chain: identity.chainDER, password: password)
    }
    func inspectExport(_ bytes: Data, password: Data) throws -> Owner.ExportInspection {
      let stored = try JSONDecoder().decode(Archive.self, from: bytes)
      guard stored.passwordHash == BackendArrivalSigning.hash(password) else { throw Owner.Failure.verification }
      return .init(identityCertificateDER: [stored.leaf], chainDER: stored.chain)
    }
    func randomPassword() -> Data {
      lock.withLock { state.passwords += 1 }
      return Data(UUID().uuidString.utf8)
    }
    private func destination(_ path: String) throws {
      // All double mutations are constrained to a fixture path too, so a wrong adapter call
      // fails before opening an external path even if another assertion is wrong.
      guard path.contains("/arrival-g40-"), path.hasSuffix("/deck/Signing/arrival-signing.keychain-db") else {
        lock.withLock { state.externalMutations.append(path) }
        throw Owner.Failure.unsafePath
      }
    }
    func createIsolated(at path: String, password: Data) throws {
      try destination(path)
      try Data([0]).write(to: URL(fileURLWithPath: path))
      lock.withLock { state.creations += 1 }
    }
    func unlock(at path: String, password: Data) throws { try destination(path) }
    func importIdentity(_ bytes: Data, at path: String, password: Data) throws {
      try destination(path)
      let actual = try inspectExport(bytes, password: password)
      lock.withLock {
        state.imports += 1
        state.items[path] = .init(certificateDER: actual.chainDER, identityCertificateDER: actual.identityCertificateDER)
      }
    }
    func addCertificate(_ bytes: Data, at path: String) throws {
      try destination(path)
      lock.withLock { state.items[path] = .init(certificateDER: [bytes], identityCertificateDER: []) }
    }
    func inspect(at path: String) -> Owner.Inspection {
      lock.withLock {
        state.inspections += 1
        return state.items[path] ?? .init(certificateDER: [], identityCertificateDER: [])
      }
    }
    func remove(certificateDER: Data, identity: Bool, at path: String) throws {
      try destination(path)
      lock.withLock {
        state.removals.append(path)
        let old = state.items[path]
        state.items[path] = .init(certificateDER: old?.certificateDER.filter { $0 != certificateDER } ?? [],
          identityCertificateDER: old?.identityCertificateDER.filter { $0 != certificateDER } ?? [])
      }
    }
  }

  /// Synthetic X.509 DER with real in-memory P256 signatures. It exercises G45 and Security's
  /// certificate parser without persisting a key, opening Keychain or invoking a provider.
  static func certificate(serial: UInt8, eku: String?, expired: Bool = false,
    subject: String = "Synthetic", keyByte: UInt8 = 1, issuer: String? = nil, issuerKeyByte: UInt8? = nil) throws -> Data {
    func tlv(_ tag: UInt8, _ body: Data) -> Data {
      var length = body.count
      var count: [UInt8] = []
      repeat {
        count.insert(UInt8(length & 255), at: 0)
        length >>= 8
      } while length > 0
      let header = body.count < 128 ? [tag, UInt8(body.count)] : [tag, 0x80 | UInt8(count.count)] + count
      return Data(header) + body
    }
    func sequence(_ values: Data...) -> Data { tlv(0x30, values.reduce(Data(), +)) }
    func oid(_ bytes: [UInt8]) -> Data { tlv(0x06, Data(bytes)) }
    func name(_ value: String) -> Data { sequence(tlv(0x31, sequence(oid([0x55, 0x04, 0x03]), tlv(0x0c, Data(value.utf8))))) }
    let key = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: keyByte, count: 32))
    let signer = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: issuerKeyByte ?? keyByte, count: 32))
    let algorithm = sequence(oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]))
    let publicKey = sequence(sequence(oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]),
      oid([0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07])), tlv(0x03, Data([0]) + key.publicKey.x963Representation))
    let validity = sequence(tlv(0x17, Data("200101000000Z".utf8)),
      tlv(0x17, Data((expired ? "210101000000Z" : "491231235959Z").utf8)))
    var extensions = Data()
    if let eku {
      let last = UInt8(eku.split(separator: ".").last ?? "0") ?? 0
      extensions = tlv(0xa3, sequence(sequence(oid([0x55, 0x1d, 0x25]),
        tlv(0x04, sequence(oid([0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, last]))))))
    }
    let tbs = sequence(tlv(0xa0, tlv(0x02, Data([2]))), tlv(0x02, Data([serial])), algorithm,
      name(issuer ?? subject), validity, name(subject), publicKey, extensions)
    let signature = try signer.signature(for: tbs).derRepresentation
    return sequence(tbs, algorithm, tlv(0x03, Data([0]) + signature))
  }
}
