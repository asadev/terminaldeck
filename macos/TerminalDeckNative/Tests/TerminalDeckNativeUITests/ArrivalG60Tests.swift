import CryptoKit
import Darwin
import Foundation
import Synchronization
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// Written only. Native bounded file reads, ledger aliases, bundle signing and journal staging use
/// real scratch owners. Git/service/original-policy ports are synthetic; they prove no native login.
final class ArrivalG60Tests: XCTestCase, @unchecked Sendable {
  func testCaptureUsesRetainedRepositoryIdentityAndBoundedNativeReads() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let body = Data(repeating: 83, count: CloudArrivalBundle.readBufferBytes * 2 + 17)
    try f.write("tracked.txt", body)
    let result = try await f.capture()
    XCTAssertEqual(result.facts.repoId, f.repositoryId)
    let file = try XCTUnwrap(result.files.first { $0.role == .workingFile })
    let original = try f.owner.saved("tracked.txt")
    XCTAssertEqual(file.entryId, original.original.recordId)
    XCTAssertEqual(file.versionId, original.original.versionId)
    XCTAssertEqual(file.sha256, CloudSecretsCrypto.hash(body))
    let opened = try await f.sender.body(file)
    XCTAssertEqual(opened, body)
    XCTAssertGreaterThan(f.owner.reads("tracked.txt"), 6)
    XCTAssertEqual(try BackendCodeBackupLedger(file: f.ledgerFile).arrivalAliases().count, 2)
    XCTAssertFalse(String(decoding: try BackendArrivalW2Code.manifest(result), as: UTF8.self).contains(f.directory.path))
  }

  func testIgnoredProjectLogsAndGitListsHaveDisjointCompleteCoverage() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    try f.write("logs/session.log", Data("project-owned history".utf8), ignored: true)
    try f.write(".build/handwritten.txt", Data("project work despite its name".utf8), ignored: true)
    try f.write("other.bin", Data([1, 4, 9]), ignored: true)
    f.git.duplicateIgnored("tracked.txt")
    let result = try await f.capture()
    let files = result.facts.worktrees.flatMap(\.files)
    XCTAssertEqual(Set(files.map { $0.path.segments.joined(separator: "/") }),
      ["tracked.txt", "logs/session.log", ".build/handwritten.txt", "other.bin"])
    XCTAssertEqual(files.count, 4)
    XCTAssertEqual(result.files.filter { $0.role == .workingFile }.count, 4)
    let commands = f.git.commands()
    XCTAssertTrue(commands.contains(["ls-files", "--others", "--ignored", "--exclude-standard", "-z"]))
    XCTAssertFalse(commands.contains { $0.contains("push") || $0.contains("fetch") })
  }

  func testIgnoredNestedRepositoryIsDelegatedWithoutDuplicatingItsWorkingFiles() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let child = f.repo.appendingPathComponent("vendor")
    try FileManager.default.createDirectory(at: child.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try f.write("vendor/local.log", Data("child repository work".utf8), ignored: true)
    let candidates = try await ArrivalRepositoryNativeFiles().repositoryCandidates(in: f.repo)
    XCTAssertEqual(Set(candidates.map(\.path)), [f.repo.path, child.path])
    try f.admitNested(child)
    let parent = try await f.capture()
    XCTAssertFalse(parent.facts.worktrees.flatMap(\.files).contains { $0.path.segments.first == "vendor" })
    XCTAssertEqual(f.owner.reads("vendor/local.log"), 0)
    // The ordinary inventory/composition owner must capture the independently discovered child.
  }

  func testUnadmittedNestedRepositoryRefusesBeforeAParentCanClaimComplete() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let child = f.repo.appendingPathComponent("new-child")
    try FileManager.default.createDirectory(at: child.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try f.write("new-child/owned.log", Data("not yet admitted".utf8), ignored: true)
    do {
      _ = try await f.capture()
      XCTFail("An unknown child became an empty/delegated complete source")
    } catch {
      XCTAssertEqual(error as? BackendArrivalB2CodeOwners.Unavailable, .incompleteInventory)
    }
    XCTAssertEqual(f.pack.calls(), 0)
    XCTAssertTrue(f.owner.originals().isEmpty)
  }

  func testSymlinkBytesAreInertAndStillUsePerReadLocalPolicy() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let target = "../outside-project.txt"
    let outside = f.directory.appendingPathComponent("outside-project.txt")
    try Data("outside data never follows a link".utf8).write(to: outside)
    try FileManager.default.createSymbolicLink(atPath: f.repo.appendingPathComponent("link").path, withDestinationPath: target)
    f.git.add("link", ignored: true)
    let captured = try await f.capture()
    let fact = try XCTUnwrap(captured.facts.worktrees.flatMap(\.files).first { $0.path.segments.last == "link" })
    XCTAssertEqual(fact.symlinkTarget, target)
    let payload = try XCTUnwrap(captured.files.first { $0.entryId == fact.recordId })
    let bytes = try await f.sender.body(payload)
    XCTAssertEqual(bytes, Data(target.utf8))
    f.owner.resetReadCounts()
    f.owner.onRead("link", ordinal: 1, change: .mark(.notOnThisDevice))
    do {
      _ = try await f.facts()
      XCTFail("A link read ignored its local absence mark")
    } catch { XCTAssertEqual(error as? G60Failure, .policy) }
    XCTAssertEqual(try Data(contentsOf: outside), Data("outside data never follows a link".utf8))
  }

  func testEveryLocalExclusionPreventsHashingAndSealing() async throws {
    for mark in [ArrivalLocalDisposition.notOnThisDevice, .onlyOnThisDevice, .syncOff] {
      let f = try G60Fixture()
      defer { f.remove() }
      try f.write("logs/private.log", Data("excluded project data".utf8), ignored: true)
      f.owner.mark("logs/private.log", mark)
      let result = try await f.capture()
      XCTAssertFalse(result.facts.worktrees.flatMap(\.files).contains { $0.path.segments.last == "private.log" })
      XCTAssertEqual(f.owner.reads("logs/private.log"), 0)
      XCTAssertFalse(f.owner.originals().keys.contains("logs/private.log"))
    }
  }

  func testMarkChangeBetweenNativeHashChunksStopsTheNextRead() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    try f.write("tracked.txt", Data(repeating: 7, count: CloudArrivalBundle.readBufferBytes * 3))
    f.owner.onRead("tracked.txt", ordinal: 3, change: .mark(.notOnThisDevice))
    do {
      _ = try await f.facts()
      XCTFail("A mid-read local mark was ignored")
    } catch { XCTAssertEqual(error as? G60Failure, .policy) }
    XCTAssertEqual(f.owner.reads("tracked.txt"), 3)
    XCTAssertTrue(f.owner.originals().isEmpty)
    let sends = await f.sender.count()
    XCTAssertEqual(sends, 0)
  }

  func testExpectedOriginalChangeBetweenHashChunksRefusesOldRead() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    try f.write("tracked.txt", Data(repeating: 12, count: CloudArrivalBundle.readBufferBytes * 2))
    _ = try await f.facts()
    f.owner.resetReadCounts()
    f.owner.onRead("tracked.txt", ordinal: 3, change: .head)
    do {
      _ = try await f.facts()
      XCTFail("The original changed during the bounded read")
    } catch { XCTAssertEqual(error as? G60Failure, .original) }
  }

  func testAccountAndAttachmentCancellationInsideReadReservation() async throws {
    for cancelAccount in [true, false] {
      let f = try G60Fixture()
      defer { f.remove() }
      f.owner.onRead("tracked.txt", ordinal: 2, change: cancelAccount ? .account : .attachment)
      do {
        _ = try await f.facts()
        XCTFail("A retired authority returned a working-file hash")
      } catch { XCTAssertTrue(error is CancellationError) }
      XCTAssertTrue(f.owner.originals().isEmpty)
    }
  }

  func testFinalJournalStageRechecksMarkAfterSigning() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let prepared = try await f.prepared()
    let signer: CloudSyncSigner = { bytes in
      f.owner.mark("tracked.txt", .onlyOnThisDevice)
      return try f.sign(bytes)
    }
    let sealer = try f.sealer(signer: signer)
    do {
      _ = try await ArrivalRepositoryCaptureAuthority.Access.$current.withValue(prepared.access) {
        try await sealer.seal(entryId: prepared.original.recordId, versionId: prepared.original.versionId,
          bytes: .init(Int64(prepared.bytes.count)), read: { offset, maximum in
            prepared.bytes.subdata(in: Int(offset)..<min(prepared.bytes.count, Int(offset) + maximum))
          })
      }
      XCTFail("A marked original was staged after signer suspension")
    } catch { XCTAssertEqual(error as? G60Failure, .policy) }
    let sends = await f.sender.count()
    XCTAssertEqual(sends, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.journalDirectory.path))
  }

  func testBothLifetimesFenceTheFinalJournalStage() async throws {
    for cancelAccount in [true, false] {
      let f = try G60Fixture()
      defer { f.remove() }
      let prepared = try await f.prepared()
      let sealer = try f.sealer(signer: { bytes in
        if cancelAccount { f.owner.account.invalidate() } else { f.owner.attachment.invalidate() }
        return try f.sign(bytes)
      })
      do {
        _ = try await ArrivalRepositoryCaptureAuthority.Access.$current.withValue(prepared.access) {
          try await sealer.seal(entryId: prepared.original.recordId, versionId: prepared.original.versionId,
            bytes: .init(Int64(prepared.bytes.count)), read: { offset, maximum in
              prepared.bytes.subdata(in: Int(offset)..<min(prepared.bytes.count, Int(offset) + maximum))
            })
        }
        XCTFail("Cancelled final stage succeeded")
      } catch { XCTAssertTrue(error is CancellationError) }
      let sends = await f.sender.count()
      XCTAssertEqual(sends, 0)
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.journalDirectory.path))
    }
  }

  func testEmptyWorkingFileStillChecksPolicyBeforeSeal() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    try f.write("tracked.txt", Data())
    let prepared = try await f.prepared()
    f.owner.mark("tracked.txt", .notOnThisDevice)
    let sealer = try f.sealer()
    do {
      _ = try await ArrivalRepositoryCaptureAuthority.Access.$current.withValue(prepared.access) {
        try await sealer.seal(entryId: prepared.original.recordId, versionId: prepared.original.versionId,
          bytes: .zero, read: { _, _ in XCTFail("Empty file read"); return Data() })
      }
      XCTFail("No policy check for an empty file")
    } catch { XCTAssertEqual(error as? G60Failure, .policy) }
  }

  func testMissingCaptureAuthorityRefusesBeforeSourceIO() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let ports = try f.capturePorts(authority: nil)
    do {
      _ = try await CloudArrivalGitCapture.capture(f.discovery, projectId: "project", rootId: "root",
        snapshotId: G60Fixture.snapshot, package: f.directory.appendingPathComponent("unused"), ports: ports)
      XCTFail("An absent owner was treated as permission")
    } catch { XCTAssertEqual(error as? ArrivalRepositoryFailure, .unavailable) }
    XCTAssertTrue(f.git.commands().isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("unused").path))
  }

  func testTrueEmptyInventoryDiffersFromFailedAndIncompleteReads() async throws {
    let empty = try G60Fixture()
    defer { empty.remove() }
    empty.git.clearLists()
    let facts = try await empty.facts()
    XCTAssertTrue(facts.sourceStable)
    XCTAssertTrue(facts.worktrees.flatMap(\.files).isEmpty)
    for failure in [G60Git.Fault.command, .truncatedIndex] {
      let f = try G60Fixture()
      defer { f.remove() }
      f.git.fault(failure)
      do {
        _ = try await f.facts()
        XCTFail("An unreadable or incomplete root became a true zero")
      } catch { XCTAssertTrue(error is ArrivalRepositoryFailure) }
    }
  }

  func testMissingTrackedMemberIsAbsenceButUnsupportedObjectIsFailure() async throws {
    let missing = try G60Fixture()
    defer { missing.remove() }
    try FileManager.default.removeItem(at: missing.repo.appendingPathComponent("tracked.txt"))
    let facts = try await missing.facts()
    XCTAssertEqual(facts.worktrees.flatMap(\.deletedPaths).map { $0.segments.last }, ["tracked.txt"])
    let unsupported = try G60Fixture()
    defer { unsupported.remove() }
    try FileManager.default.removeItem(at: unsupported.repo.appendingPathComponent("tracked.txt"))
    XCTAssertEqual(mkfifo(unsupported.repo.appendingPathComponent("tracked.txt").path, 0o600), 0)
    do {
      _ = try await unsupported.facts()
      XCTFail("An unsupported/read-failing member was silently omitted")
    } catch { XCTAssertEqual(error as? ArrivalRepositoryFailure, .unsafePath) }
  }

  func testChangedRefIndexAndWorkingFileRetryOnlyThatSnapshot() async throws {
    for change in [G60Pack.Change.ref, .index, .file] {
      let f = try G60Fixture()
      defer { f.remove() }
      f.pack.configure(change, continuously: false)
      let result = try await f.capture(snapshot: G60Fixture.snapshot)
      XCTAssertTrue(result.facts.sourceStable)
      XCTAssertEqual(f.pack.calls(), 2)
      XCTAssertEqual(result.facts.snapshotId, G60Fixture.snapshot)
      let file = try XCTUnwrap(result.files.first { $0.role == .workingFile })
      let body = try await f.sender.body(file)
      XCTAssertEqual(body, try Data(contentsOf: f.repo.appendingPathComponent("tracked.txt")))
    }
  }

  func testContinuouslyChangingSnapshotNeverReturnsPublishableResult() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    f.pack.configure(.ref, continuously: true)
    do {
      _ = try await f.capture(attempts: 2)
      XCTFail("A continuously changing repository was declared complete")
    } catch { XCTAssertEqual(error as? ArrivalGitCaptureFailure, .changingSource) }
    XCTAssertEqual(f.pack.calls(), 2)
  }

  func testOwnedScannerCallbacksDrainOnFailureBeforeReturn() async throws {
    let entered = G60Latch()
    let cancelled = G60Latch()
    let settled = Mutex(false)
    let pending = Mutex<Task<Void, Error>?>(nil)
    do {
      let _: Void = try await ArrivalRepositoryScanTask.withOwnedScope {
        let callback = Task {
          try await ArrivalRepositoryScanTask.run(cancel: { Task { await cancelled.open() } }) {
            await entered.open()
            await cancelled.wait()
            settled.withLock { $0 = true }
            try Task.checkCancellation()
          }
        }
        pending.withLock { $0 = callback }
        await entered.wait()
        throw G60Failure.injected
      }
      XCTFail("Injected scan failure disappeared")
    } catch { XCTAssertEqual(error as? G60Failure, .injected) }
    if let callback = pending.withLock({ $0 }) { _ = await callback.result }
    XCTAssertTrue(settled.withLock { $0 })
  }

  func testDrainingOneScopeDoesNotCancelAnotherOwnersCallback() async throws {
    let owned = ArrivalRepositoryScanTask.Scope()
    let other = ArrivalRepositoryScanTask.Scope()
    let entered = G60Latch()
    let released = G60Latch()
    let otherCancelled = Mutex(false)
    let work = Task {
      try await ArrivalRepositoryScanTask.$current.withValue(other) {
        try await ArrivalRepositoryScanTask.run(cancel: { otherCancelled.withLock { $0 = true } }) {
          await entered.open()
          await released.wait()
          return 7
        }
      }
    }
    await entered.wait()
    await owned.cancelAndDrain()
    XCTAssertFalse(otherCancelled.withLock { $0 })
    await released.open()
    let value = try await work.value
    XCTAssertEqual(value, 7)
    await other.cancelAndDrain()
  }

  func testConcurrentAndRepeatedDrainCancelsExactCallbackOnce() async throws {
    let scope = ArrivalRepositoryScanTask.Scope()
    let entered = G60Latch()
    let cancelled = G60Latch()
    let release = G60Latch()
    let count = Mutex(0)
    let worker = Task {
      try await ArrivalRepositoryScanTask.$current.withValue(scope) {
        try await ArrivalRepositoryScanTask.run(cancel: {
          count.withLock { $0 += 1 }
          Task { await cancelled.open() }
        }) {
          await entered.open()
          await release.wait()
          return 4
        }
      }
    }
    await entered.wait()
    let first = Task { await scope.cancelAndDrain() }
    await cancelled.wait()
    let second = Task { await scope.cancelAndDrain() }
    await release.open()
    await first.value
    await second.value
    _ = await worker.result
    await scope.cancelAndDrain()
    XCTAssertEqual(count.withLock { $0 }, 1)
  }

  func testRetiredScopeRejectsNewScannerWorkBeforeCallback() async throws {
    let scope = ArrivalRepositoryScanTask.Scope()
    await scope.cancelAndDrain()
    let invoked = Mutex(false)
    do {
      _ = try await ArrivalRepositoryScanTask.$current.withValue(scope) {
        try await ArrivalRepositoryScanTask.run { invoked.withLock { $0 = true }; return 1 }
      }
      XCTFail("Retired scanner scope admitted work")
    } catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertFalse(invoked.withLock { $0 })
  }

  func testDetachedScannerRetainsTheExactFileReadAuthority() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let prepared = try await f.prepared()
    f.owner.mark("tracked.txt", .onlyOnThisDevice)
    do {
      _ = try await ArrivalRepositoryCaptureAuthority.Access.$current.withValue(prepared.access) {
        try await ArrivalRepositoryScanTask.run {
          try await ArrivalRepositoryNativeFiles().fact(at: f.repo.appendingPathComponent("tracked.txt"))
        }
      }
      XCTFail("Detached work lost its per-file authority")
    } catch { XCTAssertEqual(error as? G60Failure, .policy) }
  }

  func testReplacingPathAfterSealerReadCannotPublishThePinnedOldDescriptor() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let sealer = try f.sealer()
    let ports = ArrivalGitCapturePorts(repository: f.ports(), git: f.pack, seal: { id, version, bytes, read in
      let result = try await sealer.seal(entryId: id, versionId: version, bytes: bytes, read: read)
      if id.hasPrefix("original-file-") {
        let old = try Data(contentsOf: f.repo.appendingPathComponent("tracked.txt"))
        try old.write(to: f.repo.appendingPathComponent("tracked.txt"), options: .atomic)
      }
      return result
    }, authority: f.owner.authority())
    do {
      _ = try await f.capture(attempts: 1, ports: ports)
      XCTFail("The old fd hid path replacement")
    } catch { XCTAssertEqual(error as? ArrivalGitCaptureFailure, .changingSource) }
  }

  func testSealerRejectsWrongOriginalRecordOrVersionBeforeReading() async throws {
    for wrongRecord in [true, false] {
      let f = try G60Fixture()
      defer { f.remove() }
      let prepared = try await f.prepared()
      let sealer = try f.sealer()
      let read = Mutex(false)
      do {
        _ = try await ArrivalRepositoryCaptureAuthority.Access.$current.withValue(prepared.access) {
          try await sealer.seal(entryId: wrongRecord ? "foreign-record" : prepared.original.recordId,
            versionId: wrongRecord ? prepared.original.versionId : UUID().uuidString.lowercased(),
            bytes: .init(1), read: { _, _ in read.withLock { $0 = true }; return Data([1]) })
        }
        XCTFail("Sealer accepted a different original")
      } catch { XCTAssertEqual(error as? ArrivalGitCaptureFailure, .invalidSeal) }
      XCTAssertFalse(read.withLock { $0 })
    }
  }

  func testAReadAuthorityForOneMemberCannotReadAnotherFile() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let prepared = try await f.prepared()
    try f.write("other.txt", Data("different member".utf8))
    do {
      _ = try await ArrivalRepositoryCaptureAuthority.Access.$current.withValue(prepared.access) {
        try await ArrivalRepositoryNativeFiles().fact(at: f.repo.appendingPathComponent("other.txt"))
      }
      XCTFail("A member selector authorized another path")
    } catch { XCTAssertEqual(error as? ArrivalRepositoryFailure, .unsafePath) }
    XCTAssertFalse(f.owner.originals().keys.contains("other.txt"))
  }

  func testWrongAccountIsRefusedInsideTheActualReadReservation() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let prepared = try await f.prepared()
    f.owner.changeAccount()
    XCTAssertThrowsError(try prepared.access.withRead { XCTFail("Foreign account read") })
    let sends = await f.sender.count()
    XCTAssertEqual(sends, 0)
  }

  func testIndependentBundleReceiptFieldsMustMatchBeforeReturningSlices() async throws {
    for corruption in G60Sender.Corruption.allCases {
      let f = try G60Fixture()
      defer { f.remove() }
      await f.sender.corrupt(corruption)
      do {
        _ = try await f.capture()
        XCTFail("Mismatched accepted receipt became a signed file reference")
      } catch { XCTAssertEqual(error as? ArrivalGitCaptureFailure, .invalidSeal) }
    }
  }

  func testSignedManifestRetainsDurableOriginalIdsAndParentsAcrossRestart() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    _ = try await f.capture()
    let first = try f.owner.saved("tracked.txt")
    try f.write("tracked.txt", Data("a new real-shaped edit".utf8))
    let result = try await f.capture()
    let latest = try f.owner.saved("tracked.txt")
    XCTAssertEqual(latest.original.recordId, first.original.recordId)
    XCTAssertEqual(latest.original.parents, [first.original.versionId])
    let bytes = try BackendArrivalW2Code.manifest(result)
    let context = f.context()
    let manifest = ArrivalManifestSlice(entryId: "code-index", versionId: result.facts.snapshotId,
      fileOffset: .zero, partOffset: .zero, length: try .init(Int64(bytes.count)), sha256: CloudSecretsCrypto.hash(bytes))
    let sealed = try await CloudArrivalBundle(context: context).seal(manifest: [manifest], rootKey: G60Fixture.root,
      signer: { try f.sign($0) }, read: { offset, maximum in
        bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + maximum))
      })
    let opened = try CloudArrivalBundle.open(sealed.ciphertext, descriptor: sealed.descriptor,
      subject: G60Fixture.subject, rootKey: G60Fixture.root, authorKey: f.publicKey)
    let decoded = try JSONDecoder().decode(ArrivalGitCaptureResult.self, from: opened.payload)
    let file = try XCTUnwrap(decoded.files.first { $0.role == .workingFile })
    XCTAssertEqual(file.original, latest.original)
    XCTAssertNotEqual(file.versionId, decoded.facts.snapshotId)
    let restarted = try G60OriginalOwner(file: f.owner.file)
    XCTAssertEqual(try restarted.saved("tracked.txt"), latest)
    XCTAssertEqual(try JSONDecoder().decode(ArrivalGitCaptureResult.self, from: bytes), result)
  }

  func testSignedOriginalMetadataCannotBeReboundToAnotherCapturedFile() throws {
    let original = ArrivalRepositoryCaptureAuthority.Original(recordId: "durable-original", versionId: G60Fixture.snapshot, parents: [])
    let inconsistent = ArrivalGitCaptureFile(entryId: "another-file", versionId: G60Fixture.snapshot, role: .workingFile,
      bytes: .zero, sha256: CloudSecretsCrypto.hash(Data()), prerequisites: [], full: true, storageClass: .secrets,
      slices: [], original: original)
    let bytes = try JSONEncoder().encode(inconsistent)
    XCTAssertThrowsError(try JSONDecoder().decode(ArrivalGitCaptureFile.self, from: bytes))
  }

  func testLegacyCaptureFileDecodesWithoutInventingOriginalProvenance() throws {
    let file = ArrivalGitCaptureFile(entryId: "legacy-file", versionId: G60Fixture.snapshot, role: .workingFile,
      bytes: .zero, sha256: CloudSecretsCrypto.hash(Data()), prerequisites: [], full: true, storageClass: .secrets, slices: [])
    let bytes = try JSONEncoder().encode(file)
    XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("original"))
    let decoded = try JSONDecoder().decode(ArrivalGitCaptureFile.self, from: bytes)
    XCTAssertNil(decoded.original)
    XCTAssertEqual(decoded, file)
  }

  func testSameFilesystemRenameKeepsLedgerAndOriginalIdentityWithoutPathDerivedIds() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let first = try await f.facts()
    let item = try f.owner.saved("tracked.txt")
    let renamed = f.directory.appendingPathComponent("renamed-project")
    try FileManager.default.moveItem(at: f.repo, to: renamed)
    let portable = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["renamed-project", ".git"])
    let alias = try BackendCodeBackupLedger.ArrivalAlias(kind: .commonDirectory, path: portable,
      node: try BackendArrivalB2CodeOwners.directoryIdentity(renamed.appendingPathComponent(".git")))
    _ = try f.ledger.arrivalAdmit(alias, repositoryId: f.repositoryId)
    XCTAssertEqual(try BackendArrivalB2CodeOwners.identity(renamed.appendingPathComponent(".git"), ledger: f.ledger), first.repoId)
    XCTAssertEqual(try G60OriginalOwner(file: f.owner.file).saved("tracked.txt").original, item.original)
  }

  func testKnownCloudFilesSurviveMarkedShorterCaptureWithoutBinAccess() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let known = try await f.capture()
    f.owner.mark("tracked.txt", .onlyOnThisDevice)
    let raw = try await f.capture()
    XCTAssertTrue(raw.facts.worktrees.flatMap(\.files).isEmpty)
    let preserved = try await CloudArrivalRepository.preservingFiles(raw, known: known) { _ in .onlyOnThisDevice }
    XCTAssertEqual(preserved.files.filter { $0.role == .workingFile }, known.files.filter { $0.role == .workingFile })
  }

  func testMissingFilePreservesKnownOriginalRatherThanTravellingDelete() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let known = try await f.capture()
    try FileManager.default.removeItem(at: f.repo.appendingPathComponent("tracked.txt"))
    let raw = try await f.capture()
    let preserved = try await CloudArrivalRepository.preservingFiles(raw, known: known) { _ in .notOnThisDevice }
    XCTAssertEqual(preserved.facts.worktrees.flatMap(\.files), known.facts.worktrees.flatMap(\.files))
    XCTAssertTrue(preserved.facts.worktrees.flatMap(\.deletedPaths).isEmpty)
  }

  func testOnlyActualMadeHereOwnershipMayExcludeIgnoredBuildLookingFiles() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    try f.write("cache/project.log", Data("authored log".utf8), ignored: true)
    try f.write("cache/runtime.bin", Data("owned disposable runtime".utf8), ignored: true)
    f.owner.madeHere("cache/runtime.bin")
    let facts = try await f.facts()
    XCTAssertTrue(facts.worktrees.flatMap(\.files).contains { $0.path.segments.last == "project.log" })
    XCTAssertFalse(facts.worktrees.flatMap(\.files).contains { $0.path.segments.last == "runtime.bin" })
    XCTAssertEqual(f.owner.reads("cache/runtime.bin"), 0)
  }

  func testInvalidMemberAndOriginalAncestryAreRejectedBeforeOwnerRead() throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let path = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["tracked.txt"])
    let invalid = ArrivalRepositoryCaptureAuthority.Member(repositoryId: f.repositoryId, worktreeId: f.worktreeId,
      path: path, relativePath: "../outside", localURL: f.repo.appendingPathComponent("tracked.txt"))
    XCTAssertThrowsError(try f.owner.authority().access(member: invalid, original: nil))
    let original = ArrivalRepositoryCaptureAuthority.Original(recordId: "file", versionId: G60Fixture.snapshot, parents: [G60Fixture.snapshot])
    XCTAssertThrowsError(try f.owner.authority().access(member: f.member(), original: original))
    XCTAssertEqual(f.owner.reads("tracked.txt"), 0)
  }

  func testOffLegacyFreeAndAbsentOwnerAttachmentsStayInert() async throws {
    for mode in ["off", "legacy", "free", "absent-owner"] {
      let f = try G60Fixture()
      defer { f.remove() }
      // Admission converts off/legacy/free capabilities into disabled Services. No content owner
      // should be reached after that existing decision, even if a ready owner bundle was supplied.
      let attachment = BackendArrivalW2Code.make(services: f.services(enabled: mode == "absent-owner"),
        owners: mode == "absent-owner" ? nil : f.owners())
      try await attachment.start()
      try await attachment.event("sources.ready")
      await attachment.stop()
      XCTAssertNil(attachment.source)
      XCTAssertNil(attachment.manual)
      XCTAssertTrue(f.calls.withLock { $0.isEmpty })
      XCTAssertTrue(f.git.commands().isEmpty)
      let sends = await f.sender.count()
      XCTAssertEqual(sends, 0)
    }
  }

  func testActiveAttachmentUsesExistingCodeToolsAndRefusesBinBeforeOwnerAccess() async throws {
    let f = try G60Fixture()
    defer { f.remove() }
    let attachment = BackendArrivalW2Code.make(services: f.services(enabled: true), owners: f.owners())
    try await attachment.start()
    do {
      let source = try XCTUnwrap(attachment.source)
      let snapshot = try await source.snapshot(projectId: nil, kind: "code")
      XCTAssertTrue(snapshot.scanComplete)
      XCTAssertEqual(f.calls.withLock { $0.filter { $0 == "watch" }.count }, 1)
      let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .session, sessionID: "test-session") },
        knownFolder: { _, folder in folder }, session: { _, _ in .null }, runnableProject: { _, value in value },
        rpc: { _ in .init(caller: .nativeApp, ownerID: BackendCompositionRoot.appOwnerID) },
        authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
      let tools = try await attachment.tools(access)
      XCTAssertEqual(Set(tools.map(\.id)), BackendArrivalCodeTools.allIDs)
      let call = BackendMCPCallContext(sessionID: "test-session", machineID: "test-device", projectRoot: f.repo.path,
        attended: false, allowedTools: BackendArrivalCodeTools.allIDs, allowedTiers: [.read, .act], cancellation: .init())
      for tool in tools {
        do {
          _ = try await tool.handler(call, .object([.init("repository", .string("project")), .init("bin", .bool(true))]))
          XCTFail("A Bin request reached an owner")
        } catch { XCTAssertTrue(error is NativeRPCError) }
      }
      XCTAssertFalse(f.calls.withLock { $0.contains("manual") })
      await attachment.stop()
      XCTAssertEqual(f.calls.withLock { $0.filter { $0 == "unwatch" }.count }, 1)
    } catch {
      await attachment.stop()
      throw error
    }
  }

  func testG11UnavailableLedgerDoesNotInventALocalOriginal() throws {
    let ledger = BackendCodeBackupLedger(file: nil)
    XCTAssertThrowsError(try ledger.arrivalOriginal(repositoryId: "unactivated", relativePath: "tracked.txt",
      fingerprint: CloudSecretsCrypto.hash(Data("observed bytes".utf8))))
  }
}

private enum G60Failure: Error, Equatable { case policy, original, account, injected, unexpected }

private actor G60Latch {
  private var opened = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  func open() {
    opened = true
    let ready = waiters
    waiters.removeAll()
    for waiter in ready { waiter.resume() }
  }
  func wait() async {
    if opened { return }
    await withCheckedContinuation { waiters.append($0) }
  }
}

/// Durable synthetic original/policy supplier for adapter tests only; never a production provider.
/// Its fixture file is outside the repository. Actual repository identities use the real ledger.
private final class G60OriginalOwner: @unchecked Sendable {
  struct Item: Codable, Equatable, Sendable {
    let original: ArrivalRepositoryCaptureAuthority.Original
    let hash: String
  }
  enum Change: Sendable { case mark(ArrivalLocalDisposition), head, account, attachment }
  private struct State {
    var subject = G60Fixture.subject
    var items: [String: Item]
    var marks: [String: ArrivalLocalDisposition] = [:]
    var madeHere: Set<String> = []
    var reads: [String: Int] = [:]
    var scheduled: [String: (Int, Change)] = [:]
  }
  let file: URL
  let account = CloudArrivalWriteLifetime()
  let attachment = CloudArrivalWriteLifetime()
  private let state: Mutex<State>
  init(file: URL) throws {
    self.file = file
    let items: [String: Item]
    if FileManager.default.fileExists(atPath: file.path) {
      items = try JSONDecoder().decode([String: Item].self, from: Data(contentsOf: file))
    } else { items = [:] }
    state = Mutex(State(items: items))
  }
  func authority() -> ArrivalRepositoryCaptureAuthority {
    .init(check: { [self] in try account.check(); try attachment.check() }, selection: { [self] member in
      try state.withLock { state in
        guard state.subject == G60Fixture.subject else { throw G60Failure.account }
        if let mark = state.marks[member.relativePath] { return .excluded(mark) }
        if state.madeHere.contains(member.relativePath) { return .madeHere }
        return .required(state.items[member.relativePath]?.original)
      }
    }, original: { [self] member, fact in
      try state.withLock { state in
        guard state.subject == G60Fixture.subject else { throw G60Failure.account }
        if let known = state.items[member.relativePath], known.hash == fact.sha256 { return known.original }
        let prior = state.items[member.relativePath]?.original
        let original = ArrivalRepositoryCaptureAuthority.Original(recordId: prior?.recordId ?? "original-file-" + UUID().uuidString.lowercased(),
          versionId: UUID().uuidString.lowercased(), parents: prior.map { [$0.versionId] } ?? [])
        state.items[member.relativePath] = Item(original: original, hash: fact.sha256)
        try JSONEncoder().encode(state.items).write(to: file, options: .atomic)
        let readBack = try JSONDecoder().decode([String: Item].self, from: Data(contentsOf: file))
        guard readBack == state.items else { throw G60Failure.original }
        return original
      }
    }, withRead: { [self] access, operation in
      try state.withLock { state in
        state.reads[access.member.relativePath, default: 0] += 1
        if let (ordinal, change) = state.scheduled[access.member.relativePath], state.reads[access.member.relativePath] == ordinal {
          switch change {
          case .mark(let mark): state.marks[access.member.relativePath] = mark
          case .head:
            let old = state.items[access.member.relativePath]
            state.items[access.member.relativePath] = Item(original: .init(recordId: old?.original.recordId ?? "file",
              versionId: UUID().uuidString.lowercased(), parents: old.map { [$0.original.versionId] } ?? []), hash: old?.hash ?? "")
          case .account: account.invalidate()
          case .attachment: attachment.invalidate()
          }
        }
        try account.withMutation {
          try attachment.withMutation {
            guard state.subject == G60Fixture.subject else { throw G60Failure.account }
            guard state.marks[access.member.relativePath] == nil else { throw G60Failure.policy }
            guard access.expectedOriginal == state.items[access.member.relativePath]?.original else { throw G60Failure.original }
            if let fingerprint = access.fingerprint {
              guard fingerprint == state.items[access.member.relativePath]?.hash else { throw G60Failure.original }
            }
            try operation()
          }
        }
      }
    })
  }
  func saved(_ path: String) throws -> Item { try state.withLock { guard let item = $0.items[path] else { throw G60Failure.original }; return item } }
  func originals() -> [String: Item] { state.withLock { $0.items } }
  func mark(_ path: String, _ mark: ArrivalLocalDisposition) { state.withLock { $0.marks[path] = mark } }
  func madeHere(_ path: String) { _ = state.withLock { $0.madeHere.insert(path) } }
  func reads(_ path: String) -> Int { state.withLock { $0.reads[path] ?? 0 } }
  func resetReadCounts() { state.withLock { $0.reads.removeAll() } }
  func onRead(_ path: String, ordinal: Int, change: Change) { state.withLock { $0.scheduled[path] = (ordinal, change) } }
  func changeAccount() { state.withLock { $0.subject = UUID().uuidString.lowercased() } }
}

private final class G60Git: ArrivalRepositoryGitPort, @unchecked Sendable {
  enum Fault: Equatable, Sendable { case command, truncatedIndex }
  private struct State {
    var ordinary = ["tracked.txt"]
    var ignored: [String] = []
    var index = ["tracked.txt"]
    var ref = 0
    var fault: Fault?
    var commands: [[String]] = []
  }
  let repo: URL
  private let state = Mutex(State())
  init(repo: URL) { self.repo = repo }
  func add(_ path: String, ignored: Bool) {
    state.withLock { state in
      if ignored { if !state.ignored.contains(path) { state.ignored.append(path) } }
      else if !state.ordinary.contains(path) { state.ordinary.append(path) }
    }
  }
  func duplicateIgnored(_ path: String) { state.withLock { $0.ignored.append(path) } }
  func clearLists() { state.withLock { $0.ordinary = []; $0.ignored = []; $0.index = [] } }
  func bump() { state.withLock { $0.ref += 1 } }
  func fault(_ fault: Fault) { state.withLock { $0.fault = fault } }
  func commands() -> [[String]] { state.withLock { $0.commands } }
  func run(at root: URL, arguments: [String]) async throws -> ArrivalRepositoryCommandResult {
    try Task.checkCancellation()
    return try state.withLock { state in
      state.commands.append(arguments)
      if state.fault == .command { throw ArrivalRepositoryFailure.unavailable }
      let oid = String(repeating: state.ref % 2 == 0 ? "a" : "c", count: 40)
      let body: String
      switch arguments {
      case ["rev-parse", "--path-format=absolute", "--git-common-dir"]: body = repo.appendingPathComponent(".git").path + "\n"
      case ["worktree", "list", "--porcelain", "-z"]: body = "worktree " + repo.path + "\0\0"
      case ["rev-parse", "--show-object-format"]: body = "sha1\n"
      case ["for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)"]: body = "refs/heads/main\0" + oid + "\0\n"
      case ["reflog", "show", "--format=%H%x00%gs%x00%gD", "--date=raw", "-z", "refs/stash"],
           ["show-ref", "--verify", "--quiet", "refs/stash"],
           ["config", "--local", "--null", "--get-regexp", "^remote\\..*\\.url$"]:
        return .init(status: 1, bytes: Data())
      case ["symbolic-ref", "-q", "HEAD"]: body = "refs/heads/main\n"
      case ["rev-parse", "--verify", "--quiet", "HEAD"]: body = oid + "\n"
      case ["rev-parse", "--is-bare-repository"]: body = "false\n"
      case ["rev-parse", "--path-format=absolute", "--git-path", "index"]: body = repo.appendingPathComponent(".git/index").path + "\n"
      case ["ls-files", "--stage", "--debug", "-z"]:
        if state.fault == .truncatedIndex { body = "100644 " + oid + " 0\ttracked.txt\0incomplete" }
        else {
          body = state.index.map { path in
            "100644 " + String(repeating: "b", count: 40) + " 0\t" + path + "\0"
              + "  ctime: 0:0\n  mtime: 0:0\n  dev: 0 ino: 0\n  uid: 0 gid: 0\n  size: 1 flags: 0\n"
          }.joined()
        }
      case ["ls-files", "--cached", "--others", "--exclude-standard", "-z"]: body = state.ordinary.map { $0 + "\0" }.joined()
      case ["ls-files", "--others", "--ignored", "--exclude-standard", "-z"]: body = state.ignored.map { $0 + "\0" }.joined()
      case ["diff", "--cached", "--no-renames", "--name-only", "--no-ext-diff", "--no-textconv", "-z"]: body = ""
      default:
        if arguments.first == "cat-file", arguments.count == 3 {
          body = arguments[1] == "-s" ? "1\n" : "x"
        } else { throw G60Failure.unexpected }
      }
      return .init(status: 0, bytes: Data(body.utf8))
    }
  }
}

private final class G60Pack: ArrivalGitCaptureGitPort, @unchecked Sendable {
  enum Change: Sendable { case ref, index, file }
  private struct State { var calls = 0; var change: Change?; var continuously = false }
  private let state = Mutex(State())
  private let git: G60Git
  init(git: G60Git) { self.git = git }
  func configure(_ change: Change, continuously: Bool) { state.withLock { $0.change = change; $0.continuously = continuously } }
  func calls() -> Int { state.withLock { $0.calls } }
  func pack(at root: URL, roots: [String], prerequisites: [String], output: URL) async throws {
    let update = state.withLock { state -> (Change?, Int) in
      state.calls += 1
      return (state.continuously || state.calls == 1 ? state.change : nil, state.calls)
    }
    switch update.0 {
    case .ref: git.bump()
    case .index: try Data("changed exact index".utf8).write(to: git.repo.appendingPathComponent(".git/index"), options: .atomic)
    case .file: try Data("changed working bytes".utf8).write(to: git.repo.appendingPathComponent("tracked.txt"), options: .atomic)
    case nil: break
    }
    // The pack port is injected; this body exercises custody/retry, not Git object validity.
    try Data("synthetic object-only pack \(update.1)".utf8).write(to: output)
  }
  func lfsPointers(at root: URL, roots: [String]) async throws -> [CloudArrivalRepositoryFacts.LFS] { [] }
}

private actor G60Sender: ArrivalSenderPort, ArrivalReceivePartPort {
  enum Corruption: CaseIterable, Equatable, Sendable { case bundleId, descriptorHash, cipherBytes, partsRoot }
  private let journal: CloudArrivalJournal
  private let author: CloudPublicJWK
  private var descriptors: [String: ArrivalDescriptor] = [:]
  private var opened: [String: ArrivalOpenedBundle] = [:]
  private var corruption: Corruption?
  init(journal: CloudArrivalJournal, author: CloudPublicJWK) { self.journal = journal; self.author = author }
  func corrupt(_ corruption: Corruption) { self.corruption = corruption }
  func count() -> Int { descriptors.count }
  func send(descriptor: ArrivalDescriptor, priority: ArrivalPriority) async throws -> ArrivalBundleReceipt {
    let part = try XCTUnwrap(descriptor.parts.first)
    let ciphertext = try await journal.read(bundleId: descriptor.bundleId, part: part)
    let verified = try CloudArrivalBundle.open(ciphertext, descriptor: descriptor, subject: G60Fixture.subject,
      rootKey: G60Fixture.root, authorKey: author)
    descriptors[descriptor.bundleId] = descriptor
    opened[descriptor.bundleId] = verified
    return .init(bundleId: corruption == .bundleId ? UUID().uuidString.lowercased() : descriptor.bundleId,
      descriptorHash: corruption == .descriptorHash ? String(repeating: "0", count: 64) : try CloudArrivalWire.descriptorHash(descriptor),
      cipherBytes: corruption == .cipherBytes ? .zero : descriptor.cipherBytes,
      partsRoot: corruption == .partsRoot ? String(repeating: "0", count: 64) : try CloudArrivalWire.partsRoot(descriptor),
      committedAt: 1000, sequence: try .init(1))
  }
  func resume(bundleId: String) async throws -> ArrivalBundleReceipt { throw G60Failure.unexpected }
  func body(_ file: ArrivalGitCaptureFile) throws -> Data {
    var result = Data()
    for slice in file.slices {
      let value = try XCTUnwrap(opened[slice.bundleId])
      let manifest = try XCTUnwrap(value.manifest.first { $0.entryId == file.entryId && $0.versionId == file.versionId })
      XCTAssertEqual(manifest.sha256, slice.sha256)
      XCTAssertEqual(manifest.fileOffset.value, Int64(result.count))
      result.append(value.payload)
    }
    return result
  }
  func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer { throw G60Failure.unexpected }
  func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data { throw G60Failure.unexpected }
}

private final class G60Fixture: @unchecked Sendable {
  static let subject = "11111111-1111-4111-8111-111111111111"
  static let device = "22222222-2222-4222-8222-222222222222"
  static let snapshot = "33333333-3333-4333-8333-333333333333"
  static let root = Data(repeating: 37, count: 32)
  let calls = Mutex<[String]>([])
  let directory: URL
  let repo: URL
  let ledgerFile: URL
  let ledger: BackendCodeBackupLedger
  let repositoryId: String
  let worktreeId: String
  let git: G60Git
  let pack: G60Pack
  let owner: G60OriginalOwner
  let journalDirectory: URL
  let journal: CloudArrivalJournal
  let sender: G60Sender
  let publicKey: CloudPublicJWK
  private let signingKey: Data
  init() throws {
    directory = Bundle(for: ArrivalG60Tests.self).bundleURL.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent("arrival-g60-" + UUID().uuidString)
    repo = directory.appendingPathComponent("project")
    try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try Data("initial exact index".utf8).write(to: repo.appendingPathComponent(".git/index"))
    try Data("working project bytes".utf8).write(to: repo.appendingPathComponent("tracked.txt"))
    ledgerFile = directory.appendingPathComponent("code-ledger.json")
    ledger = BackendCodeBackupLedger(file: ledgerFile)
    let common = try BackendCodeBackupLedger.ArrivalAlias(kind: .commonDirectory,
      path: try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: [".git"]),
      node: try BackendArrivalB2CodeOwners.directoryIdentity(repo.appendingPathComponent(".git")))
    let receipt = try ledger.arrivalAdmit(common)
    repositoryId = receipt.repositoryId
    let worktree = try ledger.arrivalAdmit(.init(kind: .worktree,
      path: PortablePath(anchor: .project, projectId: "project", rootId: "root"),
      node: BackendArrivalB2CodeOwners.directoryIdentity(repo)), repositoryId: receipt.repositoryId)
    worktreeId = worktree.identity
    git = G60Git(repo: repo)
    pack = G60Pack(git: git)
    owner = try G60OriginalOwner(file: directory.appendingPathComponent("synthetic-originals.json"))
    journalDirectory = directory.appendingPathComponent("ciphertext")
    journal = CloudArrivalJournal(directory: journalDirectory)
    let key = P256.Signing.PrivateKey()
    signingKey = key.rawRepresentation
    publicKey = try CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation)
    sender = G60Sender(journal: journal, author: publicKey)
  }
  func remove() { try? FileManager.default.removeItem(at: directory) }
  func sign(_ bytes: Data) throws -> String {
    let key = try P256.Signing.PrivateKey(rawRepresentation: signingKey)
    return try CloudSecretsCrypto.encode(key.signature(for: bytes).rawRepresentation)
  }
  func context() -> ArrivalBundleContext {
    .init(subject: Self.subject, projectId: "project", kind: "code", storageClass: .secrets,
      keyEpoch: 1, createdBy: Self.device, createdAt: 1000)
  }
  func sealer(signer: CloudSyncSigner? = nil) throws -> ArrivalGitCaptureBundleSealer {
    try .init(context: context(), rootKey: Self.root, signer: signer ?? { [self] in try sign($0) }, journal: journal, sender: sender)
  }
  func write(_ path: String, _ data: Data, ignored: Bool = false) throws {
    let location = repo.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: location)
    git.add(path, ignored: ignored)
  }
  func admitNested(_ child: URL) throws {
    guard child.path.hasPrefix(repo.path + "/") else { throw ArrivalPathFailure.unknownRoot }
    let segments = String(child.path.dropFirst(repo.path.count + 1)).split(separator: "/").map(String.init)
    let receipt = try ledger.arrivalAdmit(.init(kind: .commonDirectory,
      path: PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: segments + [".git"]),
      node: BackendArrivalB2CodeOwners.directoryIdentity(child.appendingPathComponent(".git"))))
    _ = try ledger.arrivalAdmit(.init(kind: .worktree,
      path: PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: segments),
      node: BackendArrivalB2CodeOwners.directoryIdentity(child)), repositoryId: receipt.repositoryId)
  }
  var discovery: ArrivalRepositoryDiscovery { .init(commonGitDirectory: repo.appendingPathComponent(".git"), worktrees: [repo]) }
  func member() throws -> ArrivalRepositoryCaptureAuthority.Member {
    .init(repositoryId: repositoryId, worktreeId: worktreeId,
      path: try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["tracked.txt"]), relativePath: "tracked.txt", localURL: repo.appendingPathComponent("tracked.txt"))
  }
  func ports() -> ArrivalRepositoryPorts {
    .init(git: git, files: ArrivalRepositoryNativeFiles(), exportPath: { [self] url in
      guard url.path == repo.path || url.path.hasPrefix(repo.path + "/") else { throw ArrivalPathFailure.unknownRoot }
      let parts = url.path == repo.path ? [] : String(url.path.dropFirst(repo.path.count + 1)).split(separator: "/").map(String.init)
      return try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: parts)
    }, identity: { [self] in try BackendArrivalB2CodeOwners.identity($0, ledger: ledger) },
      credentialRef: { _ in throw G60Failure.unexpected })
  }
  func facts() async throws -> CloudArrivalRepositoryFacts {
    try await CloudArrivalRepository.captureFacts(discovery, projectId: "project", rootId: "root",
      snapshotId: Self.snapshot, ports: ports(), authority: owner.authority())
  }
  func capturePorts(authority: ArrivalRepositoryCaptureAuthority?) throws -> ArrivalGitCapturePorts {
    let sealer = try sealer()
    return .init(repository: ports(), git: pack, seal: {
      try await sealer.seal(entryId: $0, versionId: $1, bytes: $2, read: $3)
    }, authority: authority)
  }
  func capture(attempts: Int = 3, ports supplied: ArrivalGitCapturePorts? = nil,
    snapshot: String = UUID().uuidString.lowercased()) async throws -> ArrivalGitCaptureResult {
    let ports = try supplied ?? capturePorts(authority: owner.authority())
    return try await CloudArrivalGitCapture.capture(discovery, projectId: "project", rootId: "root",
      snapshotId: snapshot, package: directory.appendingPathComponent("capture-" + UUID().uuidString),
      maximumAttempts: attempts, ports: ports)
  }
  func services(enabled: Bool) -> BackendArrivalW2Code.Services {
    .init(enabled: enabled, account: .init(subject: Self.subject, deviceId: Self.device, deviceName: "Scratch computer"),
      directory: directory, lifetime: owner.account, check: { [self] in try owner.account.check() },
      epoch: { 1 }, root: { _ in Self.root }, signer: { [self] in try sign($0) }, journal: journal, sender: sender, parts: sender,
      publish: { _ in throw G60Failure.unexpected }, sourceChanged: {}, now: { 1000 })
  }
  func owners() -> BackendArrivalW2Code.Owners {
    let repository = ports()
    return .init(inventory: { [self] in
      calls.withLock { $0.append("inventory") }
      return .init(roots: [], complete: true)
    }, exportPath: repository.exportPath, projectPath: { [self] path in
      path.segments.reduce(repo) { $0.appendingPathComponent($1) }
    }, identity: repository.identity, credentialRef: repository.credentialRef, remoteReachable: { _, _ in false },
      incrementalBase: { _ in nil }, disposition: { _ in .required }, preserveFiles: { raw, prior, authority in
        try authority.check()
        return try await CloudArrivalRepository.preservingFiles(raw, known: prior) { _ in .required }
      }, writer: { _, _, _, _ in throw G60Failure.unexpected }, cloneObjects: { _, _, _ in throw G60Failure.unexpected },
      submodule: { _, _ in throw G60Failure.unexpected }, normalizedTime: { _, _ in throw G60Failure.unexpected },
      localVersion: { _ in throw G60Failure.unexpected }, retainConflict: { _ in throw G60Failure.unexpected },
      offer: { _ in throw G60Failure.unexpected }, authorName: { _ in throw G60Failure.unexpected },
      changes: { [self] in
        calls.withLock { $0.append("watch") }
        return .init(events: AsyncStream { $0.finish() }, cancel: { [self] in calls.withLock { $0.append("unwatch") } })
      }, grantRevision: { _ in "original-grant" }, progress: { _ in },
      manual: .init(owners: { [self] in calls.withLock { $0.append("manual") }; throw G60Failure.unexpected }))
  }
  struct Prepared: Sendable {
    let bytes: Data
    let original: ArrivalRepositoryCaptureAuthority.Original
    let access: ArrivalRepositoryCaptureAuthority.Access
  }
  func prepared() async throws -> Prepared {
    _ = try await facts()
    let item = try owner.saved("tracked.txt")
    return try Prepared(bytes: Data(contentsOf: repo.appendingPathComponent("tracked.txt")), original: item.original,
      access: owner.authority().access(member: member(), original: item.original, fingerprint: item.hash))
  }
}
