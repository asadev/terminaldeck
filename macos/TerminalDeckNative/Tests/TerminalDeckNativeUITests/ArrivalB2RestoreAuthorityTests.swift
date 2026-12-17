import Foundation
import Synchronization
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// Controlled Git/file/keeper owners exercise the real restore engine. They prove no native Git,
/// actual B1 reservations, production keeper, provider authentication or native behavior in this job.
@MainActor
final class ArrivalB2RestoreAuthorityTests: XCTestCase {
  func testMarkedInnerFileIsNotReadWrittenOrCredited() async throws {
    let fixture = try RestoreFixture()
    defer { fixture.remove() }
    fixture.state.withLock { $0.disposition = .notOnThisDevice }
    let result = try await fixture.restore()
    let destination = try XCTUnwrap(result.destinations.first)
    XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("arrived.txt").path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("protected.txt").path))
    let receipt = try XCTUnwrap(result.fileReceipts.first { $0.path.segments.last == "protected.txt" })
    XCTAssertEqual(receipt.arrivedBytes, 0)
    XCTAssertEqual(receipt.excludedBytes, Int64(fixture.protected.count))
    XCTAssertEqual(receipt.disposition, .notOnThisDevice)
    XCTAssertFalse(fixture.state.withLock { $0.reads.contains("protected") })
  }

  func testEveryReleasedAbsenceChoiceKeepsOnlyTheMarkedInnerFileAbsent() async throws {
    for disposition in [ArrivalLocalDisposition.notOnThisDevice, .syncOff, .onlyOnThisDevice] {
      let fixture = try RestoreFixture()
      defer { fixture.remove() }
      fixture.state.withLock { $0.disposition = disposition }
      let result = try await fixture.restore()
      XCTAssertEqual(result.fileReceipts.filter { $0.disposition != .required }.count, 1)
      XCTAssertEqual(result.fileReceipts.reduce(0) { $0 + $1.arrivedBytes }, Int64(fixture.ordinary.count))
      XCTAssertEqual(result.fileReceipts.reduce(0) { $0 + $1.excludedBytes }, Int64(fixture.protected.count))
    }
  }

  func testAccountAndAttachmentSwitchAtTheFinalPublishRefuseRename() async throws {
    for retirement in [RestoreFixture.Retirement.account, .attachment] {
      let fixture = try RestoreFixture()
      defer { fixture.remove() }
      fixture.state.withLock { $0.retirement = retirement }
      do { _ = try await fixture.restore(); XCTFail("A retired writer must not publish") }
      catch { XCTAssertTrue(error is CancellationError) }
      XCTAssertTrue(fixture.state.withLock { $0.reachedFinalPublish })
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.path))
      let journal = try fixture.savedState()
      XCTAssertEqual(journal?.phase, .publishing)
      XCTAssertTrue(journal?.trees.allSatisfy { !$0.published } == true)
    }
  }

  func testMarkChangedInsideFinalCommitRefusesPublish() async throws {
    let fixture = try RestoreFixture()
    defer { fixture.remove() }
    fixture.state.withLock { $0.changeMarkAtPublish = true }
    do { _ = try await fixture.restore(); XCTFail("The required set changed") }
    catch { XCTAssertEqual(error as? ArrivalGitRestoreFailure, .verification) }
    XCTAssertTrue(fixture.state.withLock { $0.reachedFinalPublish })
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.path))
  }

  func testDurableAliasFailureAfterRenameNeverReturnsAnAcceptedResult() async throws {
    let fixture = try RestoreFixture()
    defer { fixture.remove() }
    fixture.state.withLock { $0.failAliasWrite = true }
    do { _ = try await fixture.restore(); XCTFail("Durable owner failure must surface") }
    catch { XCTAssertEqual(error as? ArrivalRepositoryFailure, .unavailable) }
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.destination.path))
    XCTAssertEqual(fixture.state.withLock { $0.offers }, 0)
  }

  func testRestoreImportsActualOriginalIdentityIntoTheRetainedLedger() async throws {
    let fixture = try RestoreFixture()
    defer { fixture.remove() }
    let result = try await fixture.restore()
    let common = try XCTUnwrap(result.destinations.first).appendingPathComponent(".git")
    XCTAssertEqual(try BackendArrivalB2CodeOwners.identity(common, ledger: fixture.ledger), fixture.capture.facts.repoId)
    XCTAssertEqual(try BackendArrivalB2CodeOwners.identity(result.destinations[0], ledger: fixture.ledger), "original-worktree")
    let original = try fixture.ledger.arrivalOriginalAlias(identity: fixture.capture.facts.repoId,
      revision: fixture.capture.facts.snapshotId)
    XCTAssertEqual(original?.parents, ["original-parent"])
    XCTAssertEqual(original?.repositoryId, "original-repository")
  }

  func testImportedAliasesAreDurableBeforeAnAsyncVersionOwnerRefuses() async throws {
    let fixture = try RestoreFixture()
    defer { fixture.remove() }
    fixture.state.withLock { $0.failVersionRead = true }
    do { _ = try await fixture.restore(); XCTFail("Unavailable real version owner") }
    catch { XCTAssertEqual(error as? BackendArrivalB2CodeOwners.Unavailable, .originalVersions) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent(".git").path))
    XCTAssertTrue(try fixture.ledger.arrivalAliases().isEmpty)
    XCTAssertEqual(fixture.state.withLock { $0.offers }, 0)
  }

  func testExistingLiveTreeIsPreservedAndArrivingSiblingIsOffered() async throws {
    let fixture = try RestoreFixture(existingTree: true)
    defer { fixture.remove() }
    let result = try await fixture.restore()
    XCTAssertTrue(result.usedSibling)
    XCTAssertNotEqual(result.destinations.first?.path, fixture.destination.path)
    XCTAssertEqual(try Data(contentsOf: fixture.destination.appendingPathComponent("local.txt")), Data("ongoing local session".utf8))
    XCTAssertEqual(fixture.state.withLock { $0.offers }, 1)
    XCTAssertEqual(fixture.state.withLock { $0.startedAITurns }, 0)
  }

  func testConflictKeeperCallbackReplayIsIdempotentByLosingVersion() async throws {
    let fixture = try RestoreFixture(existingTree: true)
    defer { fixture.remove() }
    fixture.state.withLock { $0.concurrent = true }
    let first = try await fixture.restore()
    let second = try await fixture.restore()
    XCTAssertEqual(first.snapshotId, second.snapshotId)
    XCTAssertEqual(first.workingConflicts.count, 2)
    XCTAssertEqual(fixture.state.withLock { $0.keptVersions }, ["local-original"])
    XCTAssertEqual(fixture.state.withLock { $0.retainCalls }, 4)
    // This is the adapter's injected keeper contract, not evidence for the absent actual code keeper.
  }

  func testUnsafeSymlinkIsKeptAsInertBytesWithoutFollowingIt() async throws {
    let fixture = try RestoreFixture(linkTarget: "../../escape")
    defer { fixture.remove() }
    let result = try await fixture.restore()
    let destination = try XCTUnwrap(result.destinations.first)
    let placed = destination.appendingPathComponent("arrived.txt")
    let attributes = try FileManager.default.attributesOfItem(atPath: placed.path)
    XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeRegular)
    XCTAssertEqual(try Data(contentsOf: placed), Data("../../escape".utf8))
    XCTAssertEqual(result.inertLinks.count, 1)
  }

  func testExcludedFilePresentOnResumeCannotBeReportedArrived() async throws {
    let fixture = try RestoreFixture()
    defer { fixture.remove() }
    _ = try await fixture.restore()
    fixture.state.withLock { $0.disposition = .notOnThisDevice }
    do { _ = try await fixture.restore(); XCTFail("An excluded file is physically present") }
    catch { XCTAssertEqual(error as? ArrivalGitRestoreFailure, .verification) }
  }

  func testFullSealedFallbackSurvivesMissingRemoteAuthentication() async throws {
    let fixture = try RestoreFixture(remote: true)
    defer { fixture.remove() }
    let result = try await fixture.restore()
    XCTAssertEqual(result.snapshotId, fixture.capture.facts.snapshotId)
    XCTAssertEqual(fixture.state.withLock { $0.cloneAttempts }, 1)
    XCTAssertEqual(fixture.state.withLock { $0.imports }, 1)
  }

  func testNoGitmodulesCommandOrURLIsExecutedByControlledRestore() async throws {
    let fixture = try RestoreFixture()
    defer { fixture.remove() }
    _ = try await fixture.restore()
    let calls = fixture.state.withLock { $0.commands }
    XCTAssertFalse(calls.contains { $0.contains("submodule") || $0.contains("checkout") || $0.contains("push") })
  }

  func testAccountScanCancellationDrainsGitFileAndLFSWorkersOnly() async throws {
    for kind in ["git", "file", "lfs"] {
      let owner = ArrivalRepositoryScanTask.Scope()
      let other = ArrivalRepositoryScanTask.Scope()
      let started = StartGate()
      let independentStarted = StartGate()
      let settled = Mutex<Set<String>>([])
      let task = Task {
        try await ArrivalRepositoryScanTask.$current.withValue(owner) {
          try await ArrivalRepositoryScanTask.run {
            await started.signal()
            defer { settled.withLock { $0.insert(kind) } }
            try await Task.sleep(for: .seconds(60))
          }
        }
      }
      let independent = Task {
        try await ArrivalRepositoryScanTask.$current.withValue(other) {
          try await ArrivalRepositoryScanTask.run {
            await independentStarted.signal()
            defer { settled.withLock { $0.insert("other") } }
            try await Task.sleep(for: .seconds(60))
          }
        }
      }
      await started.wait()
      await independentStarted.wait()
      await owner.cancelAndDrain()
      XCTAssertTrue(settled.withLock { $0.contains(kind) })
      XCTAssertFalse(settled.withLock { $0.contains("other") })
      _ = await task.result
      await other.cancelAndDrain()
      _ = await independent.result
    }
  }

  func testRetiredScanScopeStartsNoNewDetachedWork() async throws {
    let scope = ArrivalRepositoryScanTask.Scope()
    await scope.cancelAndDrain()
    let ran = Mutex(false)
    do {
      try await ArrivalRepositoryScanTask.$current.withValue(scope) {
        try await ArrivalRepositoryScanTask.run { ran.withLock { $0 = true } }
      }
      XCTFail("Retired scope")
    } catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertFalse(ran.withLock { $0 })
  }

  func testParentCancellationIsForwardedToDetachedWorkerAndDrained() async throws {
    let started = StartGate()
    let settled = Mutex(false)
    let task = Task {
      try await ArrivalRepositoryScanTask.run {
        await started.signal()
        defer { settled.withLock { $0 = true } }
        try await Task.sleep(for: .seconds(60))
      }
    }
    await started.wait()
    task.cancel()
    _ = await task.result
    XCTAssertTrue(settled.withLock { $0 })
  }

  func testCancelledNativeGitCallDoesNotLaunchAProcess() async throws {
    let fixture = try RestoreFixture()
    defer { fixture.remove() }
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await ArrivalRepositoryNativeGit(scratch: fixture.journal.directory)
        .run(at: fixture.destination, arguments: ["rev-parse", "--show-object-format"])
    }
    do { _ = try await task.value; XCTFail("Already cancelled") }
    catch { XCTAssertTrue(error is CancellationError) }
  }

  private actor StartGate {
    private var started = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func signal() {
      started = true
      let pending = waiters; waiters.removeAll()
      for waiter in pending { waiter.resume() }
    }
    func wait() async {
      if started { return }
      await withCheckedContinuation { waiters.append($0) }
    }
  }

  private final class RestoreFixture: @unchecked Sendable {
    enum Retirement: Sendable { case account, attachment }
    struct State: Sendable {
      var disposition: ArrivalLocalDisposition = .required
      var retirement: Retirement?
      var changeMarkAtPublish = false
      var reachedFinalPublish = false
      var failAliasWrite = false
      var concurrent = false
      var failVersionRead = false
      var reads: [String] = []
      var offers = 0
      var startedAITurns = 0
      var imports = 0
      var cloneAttempts = 0
      var commands: [[String]] = []
      var keptVersions: Set<String> = []
      var retainCalls = 0
    }
    let state = Mutex(State())
    let account = CloudArrivalWriteLifetime()
    let attachment = CloudArrivalWriteLifetime()
    let box: URL
    let destination: URL
    let journal: CloudArrivalGitRestoreJournal
    let capture: ArrivalGitCaptureResult
    let ledger: BackendCodeBackupLedger
    let ordinary: Data
    let protected = Data("keep in Cloud".utf8)
    init(existingTree: Bool = false, linkTarget: String? = nil, remote: Bool = false) throws {
      box = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-b2-restore-" + UUID().uuidString)
      destination = box.appendingPathComponent("destination")
      let control = box.appendingPathComponent("control")
      try FileManager.default.createDirectory(at: control, withIntermediateDirectories: true)
      journal = .init(directory: control)
      ledger = BackendCodeBackupLedger(file: box.appendingPathComponent("ledger.json"))
      ordinary = Data((linkTarget ?? "verified working bytes").utf8)
      if existingTree {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("ongoing local session".utf8).write(to: destination.appendingPathComponent("local.txt"))
      }
      let root = try PortablePath(anchor: .project, projectId: "project", rootId: "root")
      let head = CloudArrivalRepositoryFacts.Head(ref: "refs/heads/main", oid: String(repeating: "1", count: 40))
      var files: [ArrivalGitCaptureFile] = [
        .init(entryId: "history", versionId: "original-history", role: .history, bytes: try .init(0),
          sha256: CloudSecretsCrypto.hash(Data()), prerequisites: [], full: true, storageClass: .secrets, slices: [])
      ]
      var working: [CloudArrivalRepositoryFacts.WorkingFile] = []
      for (index, item) in [("arrived.txt", "ordinary", ordinary), ("protected.txt", "protected", protected)].enumerated() {
        let path = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: [item.0])
        let sha = CloudSecretsCrypto.hash(item.2)
        working.append(.init(recordId: item.1, path: path, sha256: sha, bytes: Int64(item.2.count), mode: 0o100644,
          modifiedNanoseconds: 1_000_000_000, symlinkTarget: index == 0 ? linkTarget : nil, tracked: false, staged: false, unstaged: false))
        files.append(.init(entryId: item.1, versionId: "original-" + item.1, role: .workingFile, bytes: try .init(Int64(item.2.count)),
          sha256: sha, prerequisites: [], full: false, storageClass: .secrets,
          slices: [.init(bundleId: index == 0 ? "00000000-0000-4000-8000-000000000001" : "00000000-0000-4000-8000-000000000002",
            partNumber: 1, offset: try .init(0), length: try .init(Int64(item.2.count)), sha256: sha)]))
      }
      capture = .init(facts: .init(repoId: "original-repository", projectId: "project", rootId: "root", path: root,
        objectFormat: "sha1", remotes: remote ? [.init(name: "origin", url: "https://github.com/owner/repo.git", credentialRef: "opaque", reachableAtCapture: true)] : [],
        refs: [.init(name: "refs/heads/main", oid: String(repeating: "1", count: 40), symbolicTarget: nil)], head: head,
        stashes: [], worktrees: [.init(worktreeId: "original-worktree", path: root, head: head, branch: head.ref,
          localRefs: [], indexEntries: [], workingFiles: working.map(\.recordId), deletedPaths: [], files: working, indexSha256: nil)],
        submodules: [], lfs: [], historyObjects: [], requiredObjectIds: [], snapshotId: "original-snapshot",
        parents: ["original-parent"], sourceStable: true), files: files)
    }
    func remove() { try? FileManager.default.removeItem(at: box) }
    func savedState() throws -> CloudArrivalGitRestoreJournal.State? {
      try journal.load(journal.identity(account: "synthetic-account", repoId: capture.facts.repoId,
        snapshotId: capture.facts.snapshotId, destination: destination))
    }
    func restore() async throws -> ArrivalGitRestoreResult {
      let authority = ArrivalGitRestoreAuthority(disposition: { [self] path in
        path.segments.last == "protected.txt" ? state.withLock { $0.disposition } : .required
      }, commit: { [self] operation in
        if try savedState()?.phase == .publishing,
          let first = try savedState()?.trees.first,
          FileManager.default.fileExists(atPath: first.staging.path) {
          let retirement = state.withLock { value -> Retirement? in
            value.reachedFinalPublish = true
            if value.changeMarkAtPublish { value.disposition = .notOnThisDevice }
            return value.retirement
          }
          if retirement == .account { account.invalidate() }
          if retirement == .attachment { attachment.invalidate() }
        }
        try account.withMutation { try attachment.withMutation(operation) }
      }, published: { [self] facts, destinations in
        if state.withLock({ $0.failAliasWrite }) { throw ArrivalRepositoryFailure.unavailable }
        try ledger.arrivalRememberRestore(facts, destinations: destinations)
      })
      let ports = ArrivalGitRestorePorts(git: Git(owner: self), read: { [self] file, offset, maximum in
        state.withLock { $0.reads.append(file.entryId) }
        let bytes = file.entryId == "ordinary" ? ordinary : protected
        let first = Int(offset)
        return bytes.subdata(in: first..<min(first + maximum, bytes.count))
      }, project: { [self] path in path.segments.reduce(destination) { $0.appendingPathComponent($1) } },
        cloneObjects: { [self] _, _, _ in
          state.withLock { $0.cloneAttempts += 1 }
          throw ArrivalGitRestoreAuthentication(providerId: "github", remoteName: "origin")
        }, normalizedTime: { stamp, _ in stamp }, localVersion: { [self] _ in
          if state.withLock({ $0.failVersionRead }) { throw BackendArrivalB2CodeOwners.Unavailable.originalVersions }
          return state.withLock { $0.concurrent } ? .init(modifiedNanoseconds: 1, originDeviceId: "other", versionId: "local-original") : nil
        }, retainConflict: { [self] conflict in
          state.withLock {
            $0.retainCalls += 1
            $0.keptVersions.insert(conflict.incomingWins ? conflict.local.versionId : conflict.incoming.versionId)
          }
        }, offer: { [self] _ in state.withLock { $0.offers += 1 } })
      return try await CloudArrivalGitRestore.restore(capture, account: "synthetic-account", deviceId: "origin",
        deviceName: "Fixture source", journal: journal, ports: ports, authority: authority)
    }
    struct Git: ArrivalGitRestoreGitPort {
      let owner: RestoreFixture
      func run(at root: URL, gitDirectory: URL?, arguments: [String], input: Data) async throws -> ArrivalRepositoryCommandResult {
        owner.state.withLock { $0.commands.append(arguments) }
        if arguments.first == "init" {
          let directory = root.appendingPathComponent(".git")
          for name in ["objects", "refs"] { try FileManager.default.createDirectory(at: directory.appendingPathComponent(name), withIntermediateDirectories: true) }
          try Data("[core]\n".utf8).write(to: directory.appendingPathComponent("config"))
          try Data("ref: refs/heads/main\n".utf8).write(to: directory.appendingPathComponent("HEAD"))
        }
        let out: String
        switch arguments.first {
        case "for-each-ref": out = "refs/heads/main\0" + String(repeating: "1", count: 40) + "\0\n"
        case "rev-parse": out = String(repeating: "1", count: 40) + "\n"
        case "cat-file": out = arguments.contains("-t") ? "blob\n" : ""
        default: out = ""
        }
        return .init(status: 0, bytes: Data(out.utf8))
      }
      func importPack(at root: URL, pack: URL) async throws { owner.state.withLock { $0.imports += 1 } }
      func exportObjects(at root: URL, roots: [String], output: URL) async throws { try Data().write(to: output) }
    }
  }
}
