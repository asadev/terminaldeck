import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// New scratch-owner cases only. Synthetic range/receipt ports exercise the real adapter;
/// they do not stand in for joined G01/G05/native or service evidence.
@MainActor
final class ArrivalG11Tests: XCTestCase {
  func testExactG11EntryPointReachesTheActivatedRetainedFileOwner() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data("real adapter read".utf8)
    try fixture.write(bytes)
    XCTAssertThrowsError(try fixture.ledger.arrivalOriginal(repositoryId: fixture.repositoryId,
      relativePath: fixture.relativePath, fingerprint: Fixture.hash(bytes)))
    try fixture.source.activate()
    let original = try CloudArrivalWriteLifetime.$current.withValue(fixture.account) {
      try fixture.ledger.arrivalOriginal(repositoryId: fixture.repositoryId,
        relativePath: fixture.relativePath, fingerprint: Fixture.hash(bytes))
    }
    assertVersion(try fixture.original(bytes), equals: original)
    XCTAssertGreaterThan(fixture.state.withLock { $0.resolves }, 0)
  }

  func testFirstOriginalSurvivesCaptureAndFreshLedger() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data("unfinished original".utf8)
    try fixture.write(bytes)
    let first = try fixture.original(bytes)
    try await fixture.retain(fixture.entry(first, bytes: bytes), bytes: bytes)
    let fresh = try fixture.reopened()
    let replay = try fresh.original(bytes)
    assertVersion(replay, equals: first)
    XCTAssertEqual(replay.published?.versionId, first.id)
    XCTAssertEqual(try fixture.retained(first.id), bytes)
  }

  func testCaptureStagesActualBoundedOwnerRangesBeforeAcknowledgingTheOriginal() async throws {
    let fixture = try Fixture(relativePath: "logs/project-owned.log")
    defer { fixture.remove() }
    let bytes = Data("raw project log survives source shutdown".utf8)
    try fixture.write(bytes)
    let original = try fixture.original(bytes)
    try await fixture.retain(fixture.entry(original, bytes: bytes), bytes: bytes, fromWorkingFile: true)
    try FileManager.default.removeItem(at: fixture.file)
    XCTAssertEqual(try fixture.retained(original.id), bytes)
    XCTAssertTrue(try XCTUnwrap(fixture.history().originals[original.id]).retained)
  }

  func testLocalEditGetsOriginalParentAndOriginNormalizedStamp() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let before = Data("before".utf8), after = Data("after".utf8)
    try fixture.write(before)
    let parent = try fixture.original(before)
    try await fixture.retain(fixture.entry(parent, bytes: before), bytes: before)
    fixture.state.withLock { $0.normalized = 2345 }
    try fixture.write(after)
    let child = try fixture.original(after)
    XCTAssertEqual(child.parents, [parent.id])
    XCTAssertNotEqual(child.id, Fixture.hash(after))
    XCTAssertEqual(child.deviceId, Fixture.device)
    XCTAssertEqual(child.modifiedAt, 2345)
    assertVersion(try fixture.reopened().original(after), equals: child)
  }

  func testImportedOriginalIsNeverRemintedByLocalClockOrDevice() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data("imported raw".utf8)
    let original = fixture.remoteVersion(parents: [Fixture.uuid()], stamp: 17)
    let entry = try fixture.entry(original, bytes: bytes)
    try await fixture.retain(entry, bytes: bytes)
    try fixture.write(bytes)
    fixture.state.withLock { $0.normalized = 999_999 }
    let local = try fixture.original(bytes)
    assertVersion(local, equals: original)
    XCTAssertEqual(local.published, entry)
    assertVersion(try fixture.reopened().original(bytes), equals: original)
  }

  func testAncestryWinsBeforeACompetitorsLargerClock() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let parent = fixture.remoteVersion(stamp: 5000)
    let child = fixture.remoteVersion(parents: [parent.id], stamp: 1)
    let a = Data("parent".utf8), b = Data("descendant".utf8)
    try await fixture.retain(fixture.entry(parent, bytes: a), bytes: a)
    try await fixture.retain(fixture.entry(child, bytes: b), bytes: b)
    let state = try fixture.history()
    XCTAssertEqual(state.head, child.id)
    XCTAssertEqual(Set(state.originals.keys), [parent.id, child.id])
    XCTAssertEqual(try fixture.retained(parent.id), a)
  }

  func testConcurrentOriginalsKeepBothLosingBodiesAndMetadataAcrossRestart() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let ancestor = Fixture.uuid()
    let a = fixture.remoteVersion(parents: [ancestor], stamp: 4)
    let b = fixture.remoteVersion(parents: [ancestor], stamp: 9)
    let one = Data("left branch bytes".utf8), two = Data("right branch bytes".utf8)
    try await fixture.retain(fixture.entry(a, bytes: one), bytes: one)
    try await fixture.retain(fixture.entry(b, bytes: two), bytes: two)
    let fresh = try fixture.reopened()
    let history = try fresh.history()
    XCTAssertEqual(history.head, b.id)
    XCTAssertEqual(history.originals[a.id]?.parents, [ancestor])
    XCTAssertEqual(history.originals[b.id]?.deviceId, b.deviceId)
    XCTAssertEqual(try fixture.retained(a.id), one)
    XCTAssertEqual(try fixture.retained(b.id), two)
  }

  func testSameBytesDoNotCollapseIndependentImportedRevisions() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data("equal content".utf8)
    let a = fixture.remoteVersion(stamp: 2), b = fixture.remoteVersion(stamp: 3)
    try await fixture.retain(fixture.entry(a, bytes: bytes), bytes: bytes)
    try await fixture.retain(fixture.entry(b, bytes: bytes), bytes: bytes)
    XCTAssertEqual(try fixture.history().originals.count, 2)
    try fixture.write(bytes)
    assertVersion(try fixture.original(bytes), equals: b)
    let third = fixture.remoteVersion(stamp: 4)
    try await fixture.retain(fixture.entry(third, bytes: Data("other".utf8)), bytes: Data("other".utf8))
    XCTAssertThrowsError(try fixture.original(bytes))
  }

  func testChangedReplayOfAnOriginalIdentityIsRefused() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data("one identity".utf8), id = Fixture.uuid()
    let original = fixture.remoteVersion(id: id, stamp: 5)
    try await fixture.retain(fixture.entry(original, bytes: bytes), bytes: bytes)
    let forged = fixture.remoteVersion(id: id, parents: [Fixture.uuid()], stamp: 6)
    do {
      try await fixture.retain(fixture.entry(forged, bytes: bytes), bytes: bytes)
      XCTFail("An immutable original was replaced")
    } catch { XCTAssertEqual(error as? CloudFailure, .versionChanged) }
    XCTAssertEqual(try fixture.history().originals[id]?.modifiedAt, 5)
  }

  func testOutOfOrderParentsCannotCloseACycle() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let a = Fixture.uuid(), b = Fixture.uuid(), bytes = Data("cycle".utf8)
    try await fixture.retain(fixture.entry(fixture.remoteVersion(id: a, parents: [b]), bytes: bytes), bytes: bytes)
    do {
      try await fixture.retain(fixture.entry(fixture.remoteVersion(id: b, parents: [a]), bytes: bytes), bytes: bytes)
      XCTFail("Cyclic ancestry was admitted")
    } catch { XCTAssertEqual(error as? ArrivalRepositoryFailure, .invalidMetadata) }
    XCTAssertEqual(Set(try fixture.history().originals.keys), [a])
  }

  func testUnretainedObservationStaysUnknownWhileCurrentBytesAreAdmitted() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let a = Data("unretained".utf8), b = Data("replacement".utf8)
    try fixture.write(a)
    let original = try fixture.original(a)
    try fixture.write(b)
    let current = try fixture.original(b)
    XCTAssertEqual(current.parents, [original.id])
    XCTAssertEqual(try fixture.history().head, current.id)
    let provenance = try fixture.ledger.arrivalProvenance(subject: Fixture.subject,
      repositoryId: fixture.repositoryId, relativePath: fixture.relativePath)
    XCTAssertEqual(provenance.count, 2)
    XCTAssertFalse(try XCTUnwrap(provenance.first { $0.id == original.id }).retained)
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.box.appendingPathComponent("retained").appendingPathComponent(original.id).path))
  }

  func testFailedRangePinLeavesRetryOnTheSameDurableOriginal() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data("retry exact original".utf8)
    try fixture.write(bytes)
    let original = try fixture.original(bytes)
    fixture.state.withLock { $0.pinFailure = true }
    do { try await fixture.retain(fixture.entry(original, bytes: bytes), bytes: bytes); XCTFail("Pin failure was ignored") }
    catch { XCTAssertEqual(error as? Fixture.Failure, .pin) }
    assertVersion(try fixture.reopened().original(bytes), equals: original)
    XCTAssertEqual(fixture.state.withLock { $0.keeperCalls }, 0)
  }

  func testEveryLocalMarkPrecedesWorkingReadsIncludingIgnoredProjectLogs() throws {
    for path in ["source.swift", "logs/ignored.log"] {
      for disposition in [ArrivalLocalDisposition.notOnThisDevice, .onlyOnThisDevice, .syncOff] {
        let fixture = try Fixture(relativePath: path)
        defer { fixture.remove() }
        let bytes = Data("project owned bytes".utf8)
        try fixture.write(bytes)
        try fixture.mark(disposition)
        XCTAssertThrowsError(try fixture.original(bytes)) { error in
          XCTAssertEqual(error as? BackendArrivalB2CodeOwners.OriginalFailure, .excluded(disposition))
        }
        XCTAssertFalse(try fixture.hasOriginal())
        XCTAssertEqual(fixture.state.withLock { $0.pinCalls }, 0)
      }
    }
  }

  func testNewOnlyHereMarkBlocksTheNextBoundedRead() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data("abcdefgh".utf8)
    try fixture.write(bytes)
    _ = try fixture.original(bytes)
    XCTAssertEqual(try fixture.read(bytes, offset: 0, maximum: 3), Data("abc".utf8))
    try fixture.mark(.onlyOnThisDevice)
    XCTAssertThrowsError(try fixture.read(bytes, offset: 3, maximum: 3))
    XCTAssertEqual(try Data(contentsOf: fixture.file), bytes)
  }

  func testMarkIntroducedDuringDigestStopsBeforeNextRead() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data(repeating: 65, count: CloudArrivalBundle.readBufferBytes * 2)
    try fixture.write(bytes)
    fixture.state.withLock { $0.markAtCheck = 6 }
    XCTAssertThrowsError(try fixture.original(bytes))
    XCTAssertFalse(try fixture.hasOriginal())
    XCTAssertEqual(try fixture.disposition(), .onlyOnThisDevice)
  }

  func testHandDeletedKnownFilePersistsNotHereAndRestartDoesNotReadIt() throws {
    let fixture = try Fixture(relativePath: "logs/owned-history.log")
    defer { fixture.remove() }
    let bytes = Data("lasting history".utf8)
    try fixture.write(bytes)
    let original = try fixture.original(bytes)
    try FileManager.default.removeItem(at: fixture.file)
    XCTAssertThrowsError(try fixture.original(bytes))
    XCTAssertEqual(try fixture.disposition(), .notOnThisDevice)
    let fresh = try fixture.reopened()
    XCTAssertThrowsError(try fresh.original(bytes))
    XCTAssertEqual(try fresh.history().head, original.id)
    XCTAssertEqual(try fresh.disposition(), .notOnThisDevice)
  }

  func testMissingWholeRootNeverMakesLocalOrTravellingDeleteEvidence() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data("known file".utf8)
    try fixture.write(bytes)
    _ = try fixture.original(bytes)
    try FileManager.default.removeItem(at: fixture.root)
    XCTAssertThrowsError(try fixture.original(bytes))
    XCTAssertEqual(try fixture.disposition(), .required)
    XCTAssertEqual(fixture.state.withLock { $0.absenceWrites }, 0)
    XCTAssertEqual(try fixture.history().originals.count, 1)
  }

  func testMissingNeverCapturedMemberDoesNotInventAnOriginalOrMark() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    XCTAssertThrowsError(try fixture.original(Data()))
    XCTAssertFalse(try fixture.hasOriginal())
    XCTAssertEqual(try fixture.disposition(), .required)
  }

  func testLeafSymlinkTravelsAsInertTextAndTargetIsUntouched() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let target = fixture.box.appendingPathComponent("outside.txt")
    let outside = Data("outside ownership".utf8)
    try outside.write(to: target)
    try FileManager.default.createSymbolicLink(atPath: fixture.file.path, withDestinationPath: "../outside.txt")
    let link = Data("../outside.txt".utf8)
    let version = try fixture.original(link)
    XCTAssertEqual(version.parents, [])
    XCTAssertEqual(try fixture.read(link, offset: 3, maximum: 99), Data("outside.txt".utf8))
    XCTAssertEqual(try Data(contentsOf: target), outside)
  }

  func testSymlinkParentIsRejectedWithoutFollowingIt() throws {
    let fixture = try Fixture(relativePath: "linked/file.txt")
    defer { fixture.remove() }
    let outside = fixture.box.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try Data("outside".utf8).write(to: outside.appendingPathComponent("file.txt"))
    try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("linked"), withDestinationURL: outside)
    XCTAssertThrowsError(try fixture.original(Data("outside".utf8)))
    XCTAssertFalse(try fixture.hasOriginal())
    XCTAssertEqual(fixture.state.withLock { $0.absenceWrites }, 0)
  }

  func testUnsafeMemberAddressesFailBeforeTheRegisteredResolver() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    for path in ["", "/absolute", "../escape", "a/../b", "a//b", "a/./b", "a\\b", "a\0b"] {
      XCTAssertThrowsError(try fixture.source.original(repositoryId: fixture.repositoryId,
        relativePath: path, fingerprint: Fixture.hash(Data())))
    }
    XCTAssertEqual(fixture.state.withLock { $0.resolves }, 0)
  }

  func testConstructorAndUnavailableLedgerDoNoSourceIO() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    XCTAssertEqual(fixture.state.withLock { $0.resolves }, 0)
    XCTAssertEqual(fixture.state.withLock { $0.pinCalls }, 0)
    let unavailable = BackendCodeBackupLedger(file: nil)
    XCTAssertThrowsError(try unavailable.arrivalOriginal(repositoryId: fixture.repositoryId,
      relativePath: fixture.relativePath, fingerprint: Fixture.hash(Data())))
    XCTAssertEqual(fixture.state.withLock { $0.resolves }, 0)
  }

  func testSourceChangedAfterDigestIsRefusedBeforeDurableOriginalAdmission() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data("before mutation".utf8)
    try fixture.write(bytes)
    fixture.state.withLock { $0.mutateAtNormalize = true }
    XCTAssertThrowsError(try fixture.original(bytes))
    XCTAssertFalse(try fixture.hasOriginal())
  }

  func testCaptureRejectsAnUnadmittedRevisionBeforeWorkingFileReads() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data("working bytes".utf8)
    try fixture.write(bytes)
    let entry = try fixture.entry(fixture.remoteVersion(), bytes: bytes)
    XCTAssertThrowsError(try fixture.source.validateCapture(repositoryId: fixture.repositoryId,
      relativePath: fixture.relativePath, entry: entry, scope: nil))
    XCTAssertEqual(fixture.state.withLock { $0.checks }, 0)
    XCTAssertFalse(try fixture.hasOriginal())
  }

  func testWrongObservedHashCannotCreateAnOriginal() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try fixture.write(Data("actual".utf8))
    XCTAssertThrowsError(try fixture.original(Data("claimed".utf8)))
    XCTAssertFalse(try fixture.hasOriginal())
  }

  func testWrongAccountIsRejectedBeforeOwnerInventory() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scope = BackendArrivalB10Scope(subject: "foreign-subject", revision: "synthetic-revision",
      rpc: NativeRPCContext(caller: .nativeApp, ownerID: "scratch"), projects: nil, folders: nil, providers: nil)
    XCTAssertThrowsError(try fixture.source.original(repositoryId: fixture.repositoryId,
      relativePath: fixture.relativePath, fingerprint: Fixture.hash(Data()), scope: scope))
    XCTAssertEqual(fixture.state.withLock { $0.resolves }, 0)
  }

  func testWrongOriginalPathOrRootIsRefusedBeforeRangeOrKeeperAccess() async throws {
    for mismatch in ["path", "root", "project"] {
      let fixture = try Fixture()
      defer { fixture.remove() }
      let bytes = Data("wrong binding".utf8)
      let path = try PortablePath(anchor: .project, projectId: mismatch == "project" ? "other" : "project",
        rootId: mismatch == "root" ? "other" : "root", segments: mismatch == "path" ? ["repo", "other"] : ["repo", fixture.relativePath])
      let entry = try fixture.entry(fixture.remoteVersion(), bytes: bytes, path: path)
      do { try await fixture.retain(entry, bytes: bytes); XCTFail("Wrong original binding was read") }
      catch { XCTAssertEqual(error as? BackendArrivalB2CodeOwners.OriginalFailure, .wrongOriginal) }
      XCTAssertEqual(fixture.state.withLock { $0.pinCalls }, 0)
      XCTAssertEqual(fixture.state.withLock { $0.keeperCalls }, 0)
    }
  }

  func testAccountAndAttachmentRevocationAtFinalCommitDoNotAdoptMetadata() async throws {
    for retirement in [Fixture.Retirement.account, .attachment] {
      let fixture = try Fixture()
      defer { fixture.remove() }
      fixture.state.withLock { $0.retireAtFinalResolve = retirement }
      let bytes = Data("pinned before final revoke".utf8)
      do { try await fixture.retain(fixture.entry(fixture.remoteVersion(), bytes: bytes), bytes: bytes); XCTFail("Retired writer committed") }
      catch { XCTAssertTrue(error is CancellationError) }
      XCTAssertFalse(try fixture.hasOriginal())
      XCTAssertEqual(fixture.state.withLock { $0.keeperCalls }, 1)
    }
  }

  func testCurrentOwnerRevocationAfterPinRefusesFinalMetadataWrite() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    fixture.state.withLock { $0.revokeAtKeeper = true }
    let bytes = Data("owner revocation".utf8)
    do { try await fixture.retain(fixture.entry(fixture.remoteVersion(), bytes: bytes), bytes: bytes); XCTFail("Revoked owner committed") }
    catch { XCTAssertEqual(error as? Fixture.Failure, .unavailable) }
    XCTAssertFalse(try fixture.hasOriginal())
  }

  func testOffLegacyFreeAndAbsentOwnerStayInertBeforeSourceReads() throws {
    for mode in [Fixture.Mode.off, .legacy, .free, .absentOwner] {
      let fixture = try Fixture()
      defer { fixture.remove() }
      fixture.state.withLock { $0.mode = mode }
      XCTAssertThrowsError(try fixture.original(Data("unread".utf8)))
      XCTAssertEqual(fixture.state.withLock { $0.resolves }, 0)
      XCTAssertEqual(fixture.state.withLock { $0.pinCalls }, 0)
      XCTAssertFalse(try fixture.hasOriginal())
    }
  }

  func testReceiptVerifiedMoveKeepsIdentityAcrossSyntheticFilesystemsAndRestart() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let movedNode = "synthetic-volume-two:resource-24"
    let receipt = try fixture.writeMoveReceipt(node: movedNode)
    try fixture.adoptMove(receipt, node: movedNode)
    let alias = try BackendCodeBackupLedger.ArrivalAlias(kind: .commonDirectory,
      path: fixture.aliasPath, node: movedNode)
    let moved = try fixture.ledger.arrivalAdmit(alias)
    XCTAssertEqual(moved.repositoryId, fixture.repositoryId)
    XCTAssertEqual(moved.identity, fixture.repositoryId)
    XCTAssertEqual(moved.parents, [fixture.alias.revision])
    XCTAssertEqual(try BackendCodeBackupLedger(file: fixture.ledgerURL).arrivalAliases().first?.repositoryId, fixture.repositoryId)
    // This is the receipt-verifier adapter; G01's private receipt author and a real cross-volume move need joined proof.
  }

  func testFabricatedForeignStaleAndMismatchedReceiptsLeaveLedgerByteIdentical() throws {
    for invalid in ["fabricated", "foreign", "stale", "mismatch"] {
      let fixture = try Fixture()
      defer { fixture.remove() }
      let node = "synthetic-volume-two:resource-42"
      let receipt = try fixture.writeMoveReceipt(node: invalid == "mismatch" ? "other-node" : node,
        repository: invalid == "foreign" ? "other-repo" : nil, current: invalid != "stale")
      let before = try Data(contentsOf: fixture.ledgerURL)
      XCTAssertThrowsError(try fixture.adoptMove(invalid == "fabricated" ? "unknown" : receipt, node: node))
      XCTAssertEqual(try Data(contentsOf: fixture.ledgerURL), before)
    }
  }

  func testEqualPathAndCallerSuppliedOriginalCannotAuthorizeChangedResource() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let alias = try BackendCodeBackupLedger.ArrivalAlias(kind: .commonDirectory,
      path: fixture.aliasPath, node: "unrelated-volume:replacement")
    XCTAssertThrowsError(try fixture.ledger.arrivalAdmit(alias))
    XCTAssertThrowsError(try fixture.ledger.arrivalAdmit(alias, repositoryId: fixture.repositoryId))
    XCTAssertThrowsError(try fixture.ledger.arrivalAdmit(alias, repositoryId: fixture.repositoryId, original: fixture.alias))
    let forged = BackendCodeBackupLedger.ArrivalAliasReceipt(repositoryId: fixture.repositoryId,
      identity: "unregistered-alias", revision: "invented-revision", parents: [], aliases: [alias])
    XCTAssertThrowsError(try fixture.ledger.arrivalAdmit(alias, original: forged))
    XCTAssertEqual(try fixture.ledger.arrivalAliases(), [fixture.alias])
  }

  func testMoveCannotStealAnotherRepositoryResourceOrChangeItsReceipt() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let otherPath = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["other"])
    let other = try fixture.ledger.arrivalAdmit(.init(kind: .commonDirectory, path: otherPath, node: "other-resource"))
    let stolen = try fixture.writeMoveReceipt(node: "other-resource")
    XCTAssertThrowsError(try fixture.adoptMove(stolen, node: "other-resource"))
    XCTAssertNotEqual(other.repositoryId, fixture.repositoryId)
    let node = "new-resource"
    let receipt = try fixture.writeMoveReceipt(node: node)
    try fixture.adoptMove(receipt, node: node)
    try fixture.adoptMove(receipt, node: node)
    let replacement = try fixture.writeMoveReceipt(node: node)
    XCTAssertThrowsError(try fixture.adoptMove(replacement, node: node))
  }

  func testStaleLegacyWriterPreservesAllOriginalMetadata() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let stale = BackendCodeBackupLedger(file: fixture.ledgerURL)
    let bytes = Data("durable provenance".utf8), version = fixture.remoteVersion(parents: [Fixture.uuid()], stamp: 42)
    try await fixture.retain(fixture.entry(version, bytes: bytes), bytes: bytes)
    stale.setMode("project", .manual)
    try fixture.write(bytes)
    assertVersion(try fixture.reopened().original(bytes), equals: version)
  }

  func testCorruptOrRemovedLedgerDoesNotMintReplacementOriginals() throws {
    for damage in ["corrupt", "removed"] {
      let fixture = try Fixture()
      defer { fixture.remove() }
      let bytes = Data("not replaceable".utf8)
      try fixture.write(bytes)
      _ = try fixture.original(bytes)
      if damage == "corrupt" { try Data("corrupt".utf8).write(to: fixture.ledgerURL) }
      else { try FileManager.default.removeItem(at: fixture.ledgerURL) }
      XCTAssertThrowsError(try fixture.original(bytes))
      if damage == "corrupt" { XCTAssertEqual(try Data(contentsOf: fixture.ledgerURL), Data("corrupt".utf8)) }
      else { XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.ledgerURL.path)) }
    }
  }

  func testByteMismatchAtPinCannotReachKeeperOrOriginalAdoption() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let expected = Data("expected".utf8), observed = Data("changed".utf8)
    do { try await fixture.retain(fixture.entry(fixture.remoteVersion(), bytes: expected), bytes: observed); XCTFail("Wrong bytes were retained") }
    catch { XCTAssertEqual(error as? ArrivalFailure, .checksumMismatch) }
    XCTAssertEqual(fixture.state.withLock { $0.keeperCalls }, 0)
    XCTAssertFalse(try fixture.hasOriginal())
  }

  func testTrueZeroAndFailedEvidenceAreDistinctAndMissingOwnerIsNotZero() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let zero = BackendArrivalDelegatedEvidence.Fact(sourceId: "code-root", kind: "code", projectId: "project",
      coverage: .complete(items: 0, bytes: 0, root: Fixture.hash(Data())))
    let failed = BackendArrivalDelegatedEvidence.Fact(sourceId: "code-root", kind: "code", projectId: "project",
      coverage: .failed(code: "unreadable-root"))
    let complete = try fixture.source.evidence([zero], expectedSourceIds: ["code-root"])
    if case .complete(let items, let bytes, _) = try XCTUnwrap(complete.first).coverage {
      XCTAssertEqual(items, 0); XCTAssertEqual(bytes, 0)
    } else { XCTFail("True zero was erased") }
    let failure = try fixture.source.evidence([failed], expectedSourceIds: ["code-root"])
    if case .failed(let code) = try XCTUnwrap(failure.first).coverage { XCTAssertEqual(code, "unreadable-root") }
    else { XCTFail("Failure became empty complete") }
    XCTAssertThrowsError(try fixture.source.evidence([], expectedSourceIds: ["code-root"]))
  }

  func testBinOriginalIsRefusedBeforeAnyRangeKeeperOrOwnerRead() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data("manual only".utf8)
    let removed = ArrivalRemoval(intentId: Fixture.uuid(), by: Fixture.device, at: 1)
    let entry = try fixture.entry(fixture.remoteVersion(), bytes: bytes, removed: removed)
    do { try await fixture.retain(entry, bytes: bytes); XCTFail("Bin reached the source adapter") }
    catch { XCTAssertEqual(error as? BackendArrivalB2CodeOwners.OriginalFailure, .wrongOriginal) }
    XCTAssertEqual(fixture.state.withLock { $0.resolves }, 0)
    XCTAssertEqual(fixture.state.withLock { $0.pinCalls }, 0)
    XCTAssertEqual(fixture.state.withLock { $0.keeperCalls }, 0)
  }

  func testRangeBoundsAndExactEOFUseTheActualOwnerReader() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data("abcdef".utf8)
    try fixture.write(bytes)
    _ = try fixture.original(bytes)
    for (offset, maximum) in [(Int64(-1), 1), (7, 1), (0, 0), (0, CloudArrivalBundle.readBufferBytes + 1)] {
      XCTAssertThrowsError(try fixture.read(bytes, offset: offset, maximum: maximum))
    }
    XCTAssertEqual(try fixture.read(bytes, offset: 6, maximum: 1), Data())
    XCTAssertEqual(try fixture.read(bytes, offset: 4, maximum: 99), Data("ef".utf8))
  }

  func testStopCancelsAndDrainsOnlyItsOwnSuspendedRetention() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let signal = Signal()
    let bytes = Data("suspended pin".utf8)
    let entry = try fixture.entry(fixture.remoteVersion(), bytes: bytes)
    let task = Task {
      try await fixture.source.retainOriginal(repositoryId: fixture.repositoryId, relativePath: fixture.relativePath,
        entry: entry, read: { _, _ in bytes }, pin: { _, _ in
          await signal.started()
          do { try await Task.sleep(for: .seconds(3600)); throw Fixture.Failure.pin }
          catch { await signal.drained(); throw error }
        }, retain: { (_: ArrivalEntry, _: Data) in XCTFail("Cancelled stage reached keeper") })
    }
    await signal.waitForStart()
    await fixture.source.stop()
    do { try await task.value; XCTFail("Stopped retention succeeded") } catch { XCTAssertTrue(error is CancellationError) }
    let drained = await signal.wasDrained()
    XCTAssertTrue(drained)
    XCTAssertFalse(try fixture.hasOriginal())
    let newer = try fixture.reopened()
    try newer.write(bytes)
    XCTAssertNoThrow(try newer.original(bytes))
    await fixture.source.stop()
    XCTAssertNoThrow(try newer.original(bytes))
  }

  func testOldStopCannotDetachANewerBindingOnTheSameLedger() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data("newer owner stays".utf8)
    try fixture.write(bytes)
    try fixture.source.activate()
    let newest = BackendArrivalB2CodeOwners.OriginalSource(ledger: fixture.ledger, policy: fixture.policy)
    try newest.activate()
    await fixture.source.stop()
    let original = try CloudArrivalWriteLifetime.$current.withValue(fixture.account) {
      try fixture.ledger.arrivalOriginal(repositoryId: fixture.repositoryId,
        relativePath: fixture.relativePath, fingerprint: Fixture.hash(bytes))
    }
    XCTAssertFalse(original.id.isEmpty)
    await newest.stop()
    XCTAssertThrowsError(try fixture.ledger.arrivalOriginal(repositoryId: fixture.repositoryId,
      relativePath: fixture.relativePath, fingerprint: Fixture.hash(bytes)))
  }

  private func assertVersion(_ value: BackendArrivalProjects.Version, equals expected: BackendArrivalProjects.Version,
    file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(value.id, expected.id, file: file, line: line)
    XCTAssertEqual(value.parents, expected.parents, file: file, line: line)
    XCTAssertEqual(value.deviceId, expected.deviceId, file: file, line: line)
    XCTAssertEqual(value.modifiedAt, expected.modifiedAt, file: file, line: line)
  }

  private actor Signal {
    private var active = false, finished = false
    private var waiter: CheckedContinuation<Void, Never>?
    func started() { active = true; waiter?.resume(); waiter = nil }
    func drained() { finished = true }
    func waitForStart() async { if !active { await withCheckedContinuation { waiter = $0 } } }
    func wasDrained() -> Bool { finished }
  }

  private final class Fixture: @unchecked Sendable {
    enum Failure: Error { case unavailable, pin, receipt }
    enum Retirement: Sendable { case account, attachment }
    enum Mode: Equatable, Sendable { case active, off, legacy, free, absentOwner }
    struct State {
      var normalized: Int64 = 1000
      var resolves = 0, checks = 0, pinCalls = 0, keeperCalls = 0, absenceWrites = 0
      var markAtCheck: Int?, pinFailure = false, revokeAtKeeper = false, revoked = false, syncOff = false
      var retireAtKeeper: Retirement?, retireAtFinalResolve: Retirement?, mode: Mode = .active
      var mutateAtNormalize = false
    }
    static let subject = "scratch-account"
    static let device = "10000000-0000-4000-8000-000000000001"
    static let remoteDevice = "20000000-0000-4000-8000-000000000002"
    let box: URL
    let root: URL
    let ledgerURL: URL
    let ledger: BackendCodeBackupLedger
    let aliasPath: PortablePath
    let alias: BackendCodeBackupLedger.ArrivalAliasReceipt
    let repositoryId: String
    let relativePath: String
    let file: URL
    let portable: PortablePath
    final class StateBox: @unchecked Sendable {
      private let lock = NSLock()
      private var value = State()
      func withLock<T>(_ operation: (inout State) throws -> T) rethrows -> T {
        try lock.withLock { try operation(&value) }
      }
    }
    final class ScratchMarks: @unchecked Sendable {
      private let lock = NSLock()
      private let state: CloudDeleteState
      init(_ state: CloudDeleteState) { self.state = state }
      func putMark(_ mark: CloudDeleteMark) throws { try lock.withLock { try state.putMark(mark) } }
      func mark(at place: String) throws -> CloudDeleteMark? { try lock.withLock { try state.mark(at: place) } }
    }
    let state = StateBox()
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let marks: ScratchMarks
    let source: BackendArrivalB2CodeOwners.OriginalSource
    let policy: BackendArrivalB2CodeOwners.OriginalPolicy

    init(box existing: URL? = nil, relativePath: String = "file.txt") throws {
      let box = existing ?? FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g11-" + Self.uuid()).resolvingSymlinksInPath()
      self.box = box; self.relativePath = relativePath
      root = box.appendingPathComponent("repo")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      ledgerURL = box.appendingPathComponent("ledger.json")
      ledger = BackendCodeBackupLedger(file: ledgerURL)
      aliasPath = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["repo"])
      alias = try ledger.arrivalAdmit(.init(kind: .commonDirectory, path: aliasPath,
        node: BackendArrivalB2CodeOwners.directoryIdentity(root)))
      repositoryId = alias.repositoryId
      file = root.appendingPathComponent(relativePath)
      portable = try PortablePath(anchor: .project, projectId: "project", rootId: "root",
        segments: ["repo"] + relativePath.split(separator: "/").map(String.init))
      let database = try BackendCloudBrainFilesDatabase(path: box.appendingPathComponent("marks.sqlite").path, engineTables: false)
      marks = try ScratchMarks(CloudDeleteState(files: database))
      // Immutable locals avoid capturing an incompletely initialized fixture in Sendable ports.
      let root = self.root, file = self.file, path = portable, node = try BackendArrivalB2CodeOwners.directoryIdentity(root)
      let repo = repositoryId, marks = self.marks, state = self.state, account = self.account, attachment = self.attachment
      let exclusion = BackendArrivalB1FileAuthority.Exclusion()
      let binding = BackendArrivalB1FileAuthority.Binding(roots: [root], exclusion: exclusion,
        account: account, attachment: attachment, check: {})
      let authority = BackendArrivalB1FileAuthority(locks: .init(directory: box.appendingPathComponent("locks")),
        source: { source in
          guard source == "code-root" else { throw Failure.unavailable }; return binding
        }, destination: { _, _ in throw Failure.unavailable }, repository: { _, _ in throw Failure.unavailable })
      policy = .init(subject: Self.subject, deviceId: Self.device,
        account: account, attachment: attachment, authority: authority,
        resolve: { repository, relative, _ in
          let retirement = state.withLock { value -> Retirement? in
            value.resolves += 1
            return value.resolves == 2 ? value.retireAtFinalResolve : nil
          }
          switch retirement {
          case .account: account.invalidate()
          case .attachment: attachment.invalidate()
          case nil: break
          }
          guard repository == repo, relative == relativePath else { throw Failure.unavailable }
          return .init(sourceId: "code-root", repositoryId: repo, relativePath: relative,
            root: root, rootIdentity: node, path: path, provider: "project")
        }, disposition: { member in
          let makeMark = state.withLock { value in value.checks += 1; return value.markAtCheck == value.checks }
          if makeMark { try marks.putMark(.init(place: member.path.template, mark: .onlyOnThisMac, at: 1)) }
          switch try marks.mark(at: member.path.template)?.mark {
          case .notOnThisMac: return .notOnThisDevice
          case .onlyOnThisMac: return .onlyOnThisDevice
          case nil: return state.withLock { $0.syncOff ? .syncOff : .required }
          }
        }, absent: { member in
          try marks.putMark(.init(place: member.path.template, mark: .notOnThisMac, at: 1))
          state.withLock { $0.absenceWrites += 1 }
        }, normalizedTime: { _, _ in
          let (stamp, mutate) = state.withLock { ($0.normalized, $0.mutateAtNormalize) }
          if mutate { try Data("different source size after digest".utf8).write(to: file) }
          return stamp
        }, current: {
          guard state.withLock({ $0.mode == .active && !$0.revoked }) else { throw Failure.unavailable }
        }, callerScope: { nil })
      source = .init(ledger: ledger, policy: policy)
    }
    func remove() { try? FileManager.default.removeItem(at: box) }
    func reopened() throws -> Fixture { try Fixture(box: box, relativePath: relativePath) }
    static func uuid() -> String { UUID().uuidString.lowercased() }
    static func hash(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
    func write(_ bytes: Data) throws {
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try bytes.write(to: file)
    }
    func original(_ bytes: Data) throws -> BackendArrivalProjects.Version {
      try source.original(repositoryId: repositoryId, relativePath: relativePath, fingerprint: Self.hash(bytes))
    }
    func read(_ bytes: Data, offset: Int64, maximum: Int) throws -> Data {
      try source.read(repositoryId: repositoryId, relativePath: relativePath, fingerprint: Self.hash(bytes), offset: offset, maximumBytes: maximum)
    }
    func remoteVersion(id: String = Fixture.uuid(), parents: [String] = [], stamp: Int64 = 100) -> BackendArrivalProjects.Version {
      .init(id: id, parents: parents, deviceId: Self.remoteDevice, modifiedAt: stamp)
    }
    func entry(_ version: BackendArrivalProjects.Version, bytes: Data, path: PortablePath? = nil,
      removed: ArrivalRemoval? = nil) throws -> ArrivalEntry {
      let path = path ?? portable
      return ArrivalEntry(kind: "code", recordId: "working-file", projectId: path.projectId, rootId: path.rootId,
        versionId: version.id, parents: version.parents, originDeviceId: version.deviceId, modifiedAt: version.modifiedAt,
        storageClass: .secrets, keyEpoch: 1, platforms: [.macos], path: path, payloadType: "code-working-file-2",
        payload: CloudValue(.object([])), rawBytes: try ArrivalCounter(Int64(bytes.count)), rawSha256: Self.hash(bytes), slices: [], removed: removed)
    }
    func retain(_ entry: ArrivalEntry, bytes: Data, fromWorkingFile: Bool = false) async throws {
      try await source.retainOriginal(repositoryId: repositoryId, relativePath: relativePath, entry: entry,
        read: { [self] offset, maximum in
          if fromWorkingFile { return try self.read(bytes, offset: offset, maximum: maximum) }
          let start = Int(offset)
          guard start >= 0, start <= bytes.count else { throw Failure.pin }
          return bytes.subdata(in: start..<(start + min(maximum, bytes.count - start)))
        }, pin: { [self] entry, read in
          let fail = state.withLock { value in value.pinCalls += 1; return value.pinFailure }
          if fail { throw Failure.pin }
          var output = Data(), offset: Int64 = 0
          while offset < entry.rawBytes.value {
            let next = try await read(offset, 3)
            guard !next.isEmpty else { throw ArrivalFailure.checksumMismatch }
            output.append(next); offset += Int64(next.count)
          }
          guard output.count == entry.rawBytes.value, Self.hash(output) == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
          return output
        }, retain: { [self] entry, material in
          let action = state.withLock { value -> (Retirement?, Bool) in
            value.keeperCalls += 1; return (value.retireAtKeeper, value.revokeAtKeeper)
          }
          let folder = box.appendingPathComponent("retained")
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
          try material.write(to: folder.appendingPathComponent(entry.versionId), options: .atomic)
          guard try Data(contentsOf: folder.appendingPathComponent(entry.versionId)) == material else { throw Failure.pin }
          if action.1 { state.withLock { $0.revoked = true } }
          switch action.0 {
          case .account: account.invalidate()
          case .attachment: attachment.invalidate()
          case nil: break
          }
        })
    }
    func retained(_ id: String) throws -> Data { try Data(contentsOf: box.appendingPathComponent("retained").appendingPathComponent(id)) }
    func history() throws -> BackendCodeBackupLedger.ArrivalFileHistory {
      let saved = try JSONDecoder().decode(BackendCodeBackupLedger.Saved.self, from: Data(contentsOf: ledgerURL))
      let key = try BackendCodeBackupLedger.arrivalMemberKey(repositoryId: repositoryId, relativePath: relativePath)
      return try XCTUnwrap(saved.arrivalFiles[Self.subject]?[key])
    }
    func hasOriginal() throws -> Bool { try ledger.arrivalHasOriginal(subject: Self.subject, repositoryId: repositoryId, relativePath: relativePath) }
    func mark(_ disposition: ArrivalLocalDisposition) throws {
      if disposition == .syncOff { state.withLock { $0.syncOff = true }; return }
      try marks.putMark(.init(place: portable.template, mark: disposition == .notOnThisDevice ? .notOnThisMac : .onlyOnThisMac, at: 1))
    }
    func disposition() throws -> ArrivalLocalDisposition {
      switch try marks.mark(at: portable.template)?.mark {
      case .notOnThisMac: return .notOnThisDevice
      case .onlyOnThisMac: return .onlyOnThisDevice
      case nil: return .required
      }
    }
    struct MoveReceipt: Codable { let id: String; let repository: String; let node: String; let current: Bool }
    func writeMoveReceipt(node: String, repository: String? = nil, current: Bool = true) throws -> String {
      let id = Self.uuid()
      let record = MoveReceipt(id: id, repository: repository ?? repositoryId, node: node, current: current)
      try JSONEncoder().encode(record).write(to: box.appendingPathComponent(id + ".receipt"), options: .atomic)
      return id
    }
    func adoptMove(_ receipt: String, node: String) throws {
      try ledger.arrivalAdoptMove(repositoryId: repositoryId, registryReceipt: receipt, resourceIdentity: node) {
        let url = box.appendingPathComponent(receipt + ".receipt")
        guard let bytes = try? Data(contentsOf: url), let record = try? JSONDecoder().decode(MoveReceipt.self, from: bytes),
          record.id == receipt, record.repository == repositoryId, record.node == node, record.current else { throw Failure.receipt }
      }
    }
  }
}
