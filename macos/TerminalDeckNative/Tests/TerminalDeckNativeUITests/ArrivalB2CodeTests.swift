import CryptoKit
import Foundation
import Synchronization
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// New source-only fixtures. No command, provider, Keychain, installed app or real repository is used.
@MainActor
final class ArrivalB2CodeTests: XCTestCase {
  func testRandomAliasSurvivesPhysicalRenameAndLedgerReload() throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let first = box.url.appendingPathComponent("first")
    let renamed = box.url.appendingPathComponent("renamed")
    try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
    let file = box.url.appendingPathComponent("ledger.json")
    let ledger = BackendCodeBackupLedger(file: file)
    let original = try ledger.arrivalAdmit(alias(first, name: "first"))
    try FileManager.default.moveItem(at: first, to: renamed)
    let after = try ledger.arrivalAdmit(alias(renamed, name: "renamed"), expectedRevision: original.revision)
    XCTAssertEqual(after.identity, original.identity)
    XCTAssertEqual(after.repositoryId, original.repositoryId)
    XCTAssertNotEqual(after.revision, original.revision)
    XCTAssertEqual(after.parents, [original.revision])
    XCTAssertEqual(try BackendCodeBackupLedger(file: file).arrivalAliases(), [after])
    XCTAssertEqual(try ledger.arrivalOriginalAlias(identity: original.identity, revision: original.revision), original)
  }

  func testDifferentCommonDirectoriesAndWorktreesHaveIndependentIdentities() throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let ledger = BackendCodeBackupLedger(file: box.url.appendingPathComponent("ledger.json"))
    let first = try makeDirectory(box.url, "one")
    let second = try makeDirectory(box.url, "two")
    let tree = try makeDirectory(box.url, "linked")
    let a = try ledger.arrivalAdmit(alias(first, name: "one"))
    let b = try ledger.arrivalAdmit(alias(second, name: "two"))
    let w = try ledger.arrivalAdmit(alias(tree, name: "linked", kind: .worktree), repositoryId: a.repositoryId)
    XCTAssertNotEqual(a.repositoryId, b.repositoryId)
    XCTAssertEqual(w.repositoryId, a.repositoryId)
    XCTAssertNotEqual(w.identity, a.identity)
    XCTAssertEqual(try BackendArrivalB2CodeOwners.identity(tree, ledger: ledger), w.identity)
  }

  func testSubmoduleAliasRemainsWithItsChildRepository() throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let ledger = BackendCodeBackupLedger(file: box.url.appendingPathComponent("ledger.json"))
    let parent = try ledger.arrivalAdmit(alias(makeDirectory(box.url, "parent"), name: "parent"))
    let child = try ledger.arrivalAdmit(alias(makeDirectory(box.url, "child"), name: "child"))
    let sub = try ledger.arrivalAdmit(alias(makeDirectory(box.url, "module"), name: "module", kind: .submodule), repositoryId: child.repositoryId)
    XCTAssertEqual(sub.repositoryId, child.repositoryId)
    XCTAssertNotEqual(sub.repositoryId, parent.repositoryId)
  }

  func testImportPreservesOriginalReceiptAndRefusesChangedReplay() throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let ledger = BackendCodeBackupLedger(file: box.url.appendingPathComponent("ledger.json"))
    let source = try alias(makeDirectory(box.url, "imported"), name: "imported")
    let receipt = BackendCodeBackupLedger.ArrivalAliasReceipt(repositoryId: "remote-repository", identity: "remote-repository",
      revision: "original-revision", parents: ["original-parent"], aliases: [source])
    try ledger.arrivalImport(receipt)
    try ledger.arrivalImport(receipt)
    XCTAssertEqual(try ledger.arrivalOriginalAlias(identity: receipt.identity, revision: receipt.revision), receipt)
    let changed = BackendCodeBackupLedger.ArrivalAliasReceipt(repositoryId: receipt.repositoryId, identity: receipt.identity,
      revision: "another-revision", parents: [], aliases: [source])
    XCTAssertThrowsError(try ledger.arrivalImport(changed))
  }

  func testAliasCannotBeAcknowledgedWithoutDurableStorage() throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let node = try alias(makeDirectory(box.url, "repo"), name: "repo")
    let locations: [URL?] = [nil, box.url.appendingPathComponent("missing/ledger.json")]
    for location in locations {
      let ledger = BackendCodeBackupLedger(file: location)
      XCTAssertThrowsError(try ledger.arrivalAdmit(node))
      if location == nil { XCTAssertTrue(try ledger.arrivalAliases().isEmpty) }
      else { XCTAssertThrowsError(try ledger.arrivalAliases()) { XCTAssertEqual($0 as? ArrivalRepositoryFailure, .unsafePath) } }
    }
  }

  func testCorruptLedgerIsUnavailableAndIsNotOverwritten() throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let file = box.url.appendingPathComponent("ledger.json")
    let bytes = Data("damaged ledger".utf8)
    try bytes.write(to: file)
    let ledger = BackendCodeBackupLedger(file: file)
    XCTAssertThrowsError(try ledger.arrivalAdmit(alias(makeDirectory(box.url, "repo"), name: "repo")))
    XCTAssertEqual(try Data(contentsOf: file), bytes)
  }

  func testLegacyWriteDoesNotDropAcceptedAlias() throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let file = box.url.appendingPathComponent("ledger.json")
    let ledger = BackendCodeBackupLedger(file: file)
    let receipt = try ledger.arrivalAdmit(alias(makeDirectory(box.url, "repo"), name: "repo"))
    ledger.setMode("project", .manual)
    let read = BackendCodeBackupLedger(file: file)
    XCTAssertEqual(try read.arrivalAliases(), [receipt])
    XCTAssertEqual(read.mode("project"), .manual)
  }

  func testStaleLedgerWriterPreservesAnotherAcceptedAlias() throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let file = box.url.appendingPathComponent("ledger.json")
    let stale = BackendCodeBackupLedger(file: file)
    let live = BackendCodeBackupLedger(file: file)
    let receipt = try live.arrivalAdmit(alias(makeDirectory(box.url, "repo"), name: "repo"))
    stale.setMode("project", .manual)
    let read = BackendCodeBackupLedger(file: file)
    XCTAssertEqual(try read.arrivalAliases(), [receipt])
    XCTAssertEqual(read.mode("project"), .manual)
  }

  func testUnreceiptedRestoreCannotMintANewRepositoryIdentity() throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let repository = try makeDirectory(box.url, "repo")
    let common = try makeDirectory(repository, ".git")
    try Data("00000000-0000-4000-8000-000000000001".utf8).write(to: common.appendingPathComponent("td-arrival-owner"))
    let ledger = BackendCodeBackupLedger(file: box.url.appendingPathComponent("ledger.json"))
    let paths = try BackendArrivalPaths(anchors: [.init(identity: portable([]), localPath: box.url.path)])
    XCTAssertThrowsError(try BackendArrivalB2CodeOwners.admit([.init(commonGitDirectory: common, worktrees: [repository])],
      paths: paths, ledger: ledger, lifetime: CloudArrivalWriteLifetime()))
    XCTAssertTrue(try ledger.arrivalAliases().isEmpty)
  }

  func testNewGitBoundaryRefusesAnOtherwiseCurrentOwnershipCut() throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let path = try portable(["file.txt"])
    let node = BackendArrivalProjects.Node(type: .file, identity: "fixture", bytes: 0, modifiedAt: 1, mode: 0o600)
    let anchor = try BackendArrivalPaths.Anchor(identity: portable([]), localPath: box.url.path)
    try BackendArrivalB2CodeOwners.validateOwnership(path, node: node, anchors: [anchor], repositories: [], commonNodes: [:])
    _ = try makeDirectory(box.url, ".git")
    XCTAssertThrowsError(try BackendArrivalB2CodeOwners.validateOwnership(path, node: node,
      anchors: [anchor], repositories: [], commonNodes: [:]))
  }

  func testDuplicateWorkingPathsRefuseWithoutTrapping() async throws {
    let capture = try material(bytes: Data("bytes".utf8), duplicate: true)
    do { _ = try await CloudArrivalRepository.preservingFiles(capture, known: nil) { _ in .required }; XCTFail("Duplicate path") }
    catch { XCTAssertEqual(error as? ArrivalRepositoryFailure, .invalidMetadata) }
  }

  func testObjectCloneRefusesAnUnownedDestinationBeforeAnyCommand() async throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let runner = RecordingGit()
    let destination = try makeDirectory(box.url, "ordinary-repository")
    let remote = CloudArrivalRepositoryFacts.Remote(name: "origin", url: "https://github.com/owner/repo.git", credentialRef: nil, reachableAtCapture: true)
    do {
      try await BackendArrivalB2CodeOwners.cloneObjects(remote, destination: destination, format: "sha1",
        retained: retained(box, runner: runner, connected: true), scratch: box.url, check: {})
      XCTFail("Unowned destination")
    } catch { XCTAssertEqual(error as? ArrivalGitRestoreFailure, .unsafePath) }
    let calls = await runner.calls
    XCTAssertTrue(calls.isEmpty)
  }

  func testStaleRenameReceiptDoesNotChangeIdentity() throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let ledger = BackendCodeBackupLedger(file: box.url.appendingPathComponent("ledger.json"))
    let node = try alias(makeDirectory(box.url, "repo"), name: "repo")
    let receipt = try ledger.arrivalAdmit(node)
    XCTAssertThrowsError(try ledger.arrivalAdmit(node, expectedRevision: "stale"))
    XCTAssertEqual(try ledger.arrivalAliases(), [receipt])
  }

  func testActualRegisteredInventoryDistinguishesCompleteEmptyFromFailure() async throws {
    for failed in [false, true] {
      let projects = BackendCodeBackupProjects(projects: {
        if failed { throw ArrivalRepositoryFailure.unavailable }
        return []
      }, reader: BackendCodeBackupGitReader(runner: BackendGitRunner(inheritedEnvironment: [:], loginPath: { "/usr/bin" }),
        context: .init(caller: .nativeApp, ownerID: "fixture")), github: NoGitHub())
      do {
        let rows = try await projects.arrivalB2RegisteredProjects()
        XCTAssertFalse(failed)
        XCTAssertTrue(rows.isEmpty)
      } catch {
        XCTAssertTrue(failed)
        XCTAssertEqual(error as? ArrivalRepositoryFailure, .unavailable)
      }
    }
  }

  func testPinnedOwnershipIncludesCommonDirectoryAndRefusesUnknownOrChangedCuts() throws {
    let revision = Mutex("one")
    let root = try portable([])
    let repository = try portable(["repo"])
    let common = try portable(["metadata"])
    let cut = BackendArrivalB2CodeOwners.OwnershipCut(roots: [root], repositories: [repository], commonDirectories: [common],
      revision: "one", current: { revision.withLock { $0 } })
    let node = BackendArrivalProjects.Node(type: .file, identity: "fixture", bytes: 3, modifiedAt: 1, mode: 0o600)
    XCTAssertTrue(try cut.owns(portable(["repo", "source.swift"]), node: node))
    XCTAssertTrue(try cut.owns(portable(["metadata", "objects", "pack"]), node: node))
    XCTAssertFalse(try cut.owns(portable(["document.txt"]), node: node))
    XCTAssertThrowsError(try cut.owns(PortablePath(anchor: .project, projectId: "foreign", rootId: "root"), node: node))
    revision.withLock { $0 = "two" }
    XCTAssertThrowsError(try cut.owns(repository, node: node))
  }

  func testCredentialURLIsLosslesslySealedBeforeSanitization() async throws {
    let exact = "https://person:p%40ss@example.invalid/team/repo.git?token=a%2Bb&ref=main#private"
    let recorded = Mutex<[String]>([])
    let fixture = ScannerFixture(remote: exact)
    let facts = try await fixture.capture(credential: { url in
      recorded.withLock { $0.append(url) }
      return "sealed-opaque-reference"
    })
    XCTAssertEqual(recorded.withLock { $0 }, [exact])
    XCTAssertEqual(facts.remotes.first?.credentialRef, "sealed-opaque-reference")
    XCTAssertEqual(facts.remotes.first?.url, "https://example.invalid/team/repo.git?ref=main")
    XCTAssertEqual(facts.repoId, "durable-repository")
    XCTAssertFalse(facts.repoId.contains("fixture"))
  }

  func testRealScannerPreservesRefsStashesIndexStagesWorkingFilesAndLFS() async throws {
    let facts = try await ScannerFixture().capture()
    XCTAssertEqual(Set(facts.refs.map(\.name)), ["refs/heads/main", "refs/heads/unpushed", "refs/tags/v1", "refs/stash"])
    XCTAssertEqual(facts.stashes.map(\.ordinal), [0, 1])
    XCTAssertEqual(facts.stashes.last?.untrackedOid, ScannerFixture.oid("8"))
    XCTAssertEqual(facts.worktrees.first?.indexEntries.map(\.stage), [1, 2, 3])
    XCTAssertTrue(facts.worktrees.first?.files.contains(where: { !$0.tracked && $0.path.segments.last == "untracked.log" }) == true)
    XCTAssertTrue(facts.worktrees.first?.files.contains(where: { $0.staged && $0.unstaged }) == true)
    XCTAssertEqual(facts.lfs.first?.size, 104_857_600)
    XCTAssertTrue(facts.requiredObjectIds.contains(ScannerFixture.oid("8")))
    XCTAssertTrue(facts.sourceStable)
  }

  func testRealScannerKeepsLinkedWorktreeIdentitiesSeparate() async throws {
    let facts = try await ScannerFixture(linked: true).capture()
    XCTAssertEqual(facts.worktrees.count, 2)
    XCTAssertEqual(Set(facts.worktrees.map(\.worktreeId)), ["durable-worktree", "durable-linked-worktree"])
    XCTAssertEqual(facts.worktrees[1].path.segments, ["linked"])
  }

  func testSubmoduleIdentityUsesItsCommonDirectoryRatherThanTheParentWorktree() async throws {
    let facts = try await ScannerFixture(module: true).capture()
    XCTAssertEqual(facts.submodules.count, 1)
    XCTAssertEqual(facts.submodules[0].repoId, "durable-child-repository")
    XCTAssertNotEqual(facts.submodules[0].repoId, facts.repoId)
    XCTAssertNotEqual(facts.submodules[0].repoId, facts.worktrees[0].worktreeId)
  }

  func testFailedFileReadIsUnavailableNotAnEmptyCapture() async throws {
    do {
      _ = try await ScannerFixture(failFiles: true).capture()
      XCTFail("An unreadable root must not return a complete inventory")
    } catch { XCTAssertEqual(error as? ArrivalRepositoryFailure, .unavailable) }
  }

  func testRemoteTrackingRefsDoNotSupplyIncrementalEvidence() async throws {
    let facts = try await ScannerFixture().capture()
    XCTAssertNil(BackendArrivalB2CodeOwners.incrementalBase(facts, evidence: []))
  }

  func testAuthenticatedAdvertisementSuppliesOnlyExactAvailablePrerequisites() async throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let runner = RecordingGit(advertisement: ScannerFixture.oid("1") + "\trefs/heads/main\n")
    let retained = retained(box, runner: runner, connected: true)
    let evidence = try await BackendArrivalB2CodeOwners.probe(name: "origin", url: "https://github.com/owner/repo.git",
      retained: retained, scratch: box.url, check: {})
    let facts = try await ScannerFixture(remote: "https://github.com/owner/repo.git", reachable: true).capture()
    let base = BackendArrivalB2CodeOwners.incrementalBase(facts, evidence: evidence.map { [$0] } ?? [])
    XCTAssertEqual(base?.prerequisites, [ScannerFixture.oid("1")])
    XCTAssertEqual(base?.remoteName, "origin")
    let calls = await runner.calls
    XCTAssertEqual(Array(calls.first?.arguments.prefix(3) ?? []), ["ls-remote", "--refs", "--"])
    XCTAssertFalse(calls.flatMap(\.arguments).contains(where: { $0.contains("fixture-token") }))
  }

  func testMissingAuthenticationNeverRunsRemoteProbe() async throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let runner = RecordingGit()
    let evidence = try await BackendArrivalB2CodeOwners.probe(name: "origin", url: "https://github.com/owner/repo.git",
      retained: retained(box, runner: runner, connected: false), scratch: box.url, check: {})
    XCTAssertNil(evidence)
    let calls = await runner.calls
    XCTAssertTrue(calls.isEmpty)
  }

  func testTransportRefusesCommandsLocalURLsForeignHostsAndURLCredentials() async throws {
    let account = Account(connected: true)
    let refused = ["ext::sh -c touch", "file:///tmp/repo", "https://foreign.invalid/owner/repo.git", "ssh://github.com:2222/owner/repo", "https://github.com/owner/repo.git?token=unsafe"]
    for url in refused {
      do { let transport = try await account.arrivalTransport(url: url, host: "github.com"); XCTAssertNil(transport) }
      catch { XCTAssertTrue(url.contains("token=")) }
    }
  }

  func testObjectTransportUsesExistingCredentialOwnerAndNeverChecksOutOrWritesRefs() async throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let destination = try makeDirectory(box.url, ".td-arrival-fixture")
    let common = try makeDirectory(destination, ".git")
    try Data("00000000-0000-4000-8000-000000000001".utf8).write(to: common.appendingPathComponent("td-arrival-owner"))
    let runner = RecordingGit()
    let remote = CloudArrivalRepositoryFacts.Remote(name: "origin", url: "git@github.com:owner/repo.git", credentialRef: nil, reachableAtCapture: true)
    try await BackendArrivalB2CodeOwners.cloneObjects(remote, destination: destination, format: "sha1",
      retained: retained(box, runner: runner, connected: true), scratch: box.url, check: {})
    let calls = await runner.calls
    XCTAssertEqual(calls.count, 3)
    let fetch = try XCTUnwrap(calls.first { $0.arguments.first == "fetch" })
    XCTAssertTrue(fetch.arguments.contains("--no-write-fetch-head"))
    XCTAssertTrue(fetch.arguments.contains("--no-recurse-submodules"))
    XCTAssertFalse(calls.flatMap(\.arguments).contains(where: { ["checkout", "push", "submodule", "update-ref"].contains($0) }))
    XCTAssertEqual(fetch.environment["GIT_ALLOW_PROTOCOL"], "https")
    XCTAssertEqual(fetch.environment["GIT_CONFIG_GLOBAL"], "/dev/null")
  }

  func testFilePreservationRetainsKnownSealedSlicesForEveryLocalAbsenceChoice() async throws {
    let old = try material(bytes: Data("Cloud original".utf8))
    let changed = try material(bytes: Data("local edit".utf8))
    for choice in [ArrivalLocalDisposition.notOnThisDevice, .onlyOnThisDevice, .syncOff] {
      let kept = try await CloudArrivalRepository.preservingFiles(changed, known: old) { _ in choice }
      XCTAssertEqual(kept.facts.worktrees[0].files, old.facts.worktrees[0].files)
      XCTAssertTrue(kept.files.contains(old.files[1]))
      XCTAssertFalse(kept.files.contains(changed.files[1]))
    }
  }

  func testUnchangedKnownFileKeepsItsOriginalVersionAndSealedReferences() async throws {
    let old = try material(bytes: Data("original".utf8))
    let original = old.files[1]
    let recaptured = ArrivalGitCaptureFile(entryId: original.entryId, versionId: "new-capture-id",
      role: original.role, bytes: original.bytes, sha256: original.sha256, prerequisites: [], full: false,
      storageClass: original.storageClass, slices: [.init(bundleId: "00000000-0000-4000-8000-000000000003",
        partNumber: 1, offset: try .init(0), length: original.bytes, sha256: original.sha256)])
    let raw = ArrivalGitCaptureResult(facts: old.facts, files: [old.files[0], recaptured])
    let kept = try await CloudArrivalRepository.preservingFiles(raw, known: old) { _ in .required }
    XCTAssertTrue(kept.files.contains(original))
    XCTAssertFalse(kept.files.contains(recaptured))
    XCTAssertEqual(kept.facts.parents, old.facts.parents)
  }

  func testHandDeletionKeepsKnownCloudFileWithoutConsultingBin() async throws {
    let old = try material(bytes: Data("original".utf8))
    let deleted = try material(bytes: nil)
    let kept = try await CloudArrivalRepository.preservingFiles(deleted, known: old) { _ in .required }
    XCTAssertEqual(kept.facts.worktrees[0].workingFiles, old.facts.worktrees[0].workingFiles)
    XCTAssertTrue(kept.facts.worktrees[0].deletedPaths.isEmpty)
    XCTAssertTrue(kept.files.contains(old.files[1]))
  }

  func testUnknownDispositionRefusesPreservationAndMissingTreesStayUnavailable() async throws {
    let old = try material(bytes: Data("original".utf8))
    do {
      _ = try await CloudArrivalRepository.preservingFiles(try material(bytes: nil), known: old) { _ in
        throw BackendArrivalB2CodeOwners.Unavailable.fileMarks
      }
      XCTFail("Unknown marks must refuse")
    } catch { XCTAssertEqual(error as? BackendArrivalB2CodeOwners.Unavailable, .fileMarks) }
    var capture = try material(bytes: nil)
    let f = capture.facts
    capture = .init(facts: .init(repoId: f.repoId, projectId: f.projectId, rootId: f.rootId, path: f.path,
      objectFormat: f.objectFormat, remotes: f.remotes, refs: f.refs, head: f.head, stashes: [], worktrees: [],
      submodules: [], lfs: [], historyObjects: [], requiredObjectIds: [], snapshotId: f.snapshotId, parents: [], sourceStable: true), files: capture.files)
    do { _ = try await CloudArrivalRepository.preservingFiles(capture, known: old) { _ in .required }; XCTFail("Missing root") }
    catch { XCTAssertEqual(error as? ArrivalRepositoryFailure, .unavailable) }
  }

  func testNestedBundleDependenciesRetainKnownWorkingAndHistoryReferences() throws {
    let capture = try material(bytes: Data("original".utf8))
    XCTAssertEqual(BackendArrivalW2Code.referencedBundleIds(capture), Set(capture.files.flatMap { $0.slices.map(\.bundleId) }))
    XCTAssertEqual(BackendArrivalW2Code.referencedBundleIds(capture).count, 2)
  }

  func testActualNativeFileReaderRejectsSymlinkParent() async throws {
    let box = try DirectoryBox()
    defer { box.remove() }
    let target = try makeDirectory(box.url, "outside")
    try Data("private fixture".utf8).write(to: target.appendingPathComponent("file"))
    let link = box.url.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    do { _ = try await ArrivalRepositoryNativeFiles().fact(at: link.appendingPathComponent("file")); XCTFail("Unsafe parent") }
    catch { XCTAssertEqual(error as? ArrivalRepositoryFailure, .unsafePath) }
  }

  private func alias(_ directory: URL, name: String, kind: BackendCodeBackupLedger.ArrivalAliasKind = .commonDirectory) throws -> BackendCodeBackupLedger.ArrivalAlias {
    try .init(kind: kind, path: portable([name]), node: BackendArrivalB2CodeOwners.directoryIdentity(directory))
  }
  private func retained(_ box: DirectoryBox, runner: RecordingGit, connected: Bool) -> BackendArrivalB2CodeOwners.Retained {
    let projects = BackendCodeBackupProjects(projects: { [] },
      reader: BackendCodeBackupGitReader(runner: BackendGitRunner(inheritedEnvironment: [:], loginPath: { "/usr/bin" }),
        context: .init(caller: .nativeApp, ownerID: "fixture")), github: NoGitHub())
    return .init(ledger: BackendCodeBackupLedger(file: box.url.appendingPathComponent("ledger.json")),
      projects: projects, account: Account(connected: connected), git: runner, host: "github.com")
  }

  private struct NoGitHub: BackendCodeBackupGitHubReading {
    func visibility(of homes: Set<String>) async -> BackendCodeBackupGitHubAnswer { .signedOut }
  }
  private struct Account: BackendCodeBackupAccount {
    let connected: Bool
    func login() async -> String? { connected ? "fixture" : nil }
    func repositories() async -> [BackendCodeBackupRepo] { [] }
    func repository(_ home: String) async -> BackendCodeBackupRepo? { nil }
    func create(name: String, description: String) async -> BackendCodeBackupCreated { .refused("fixture") }
    func quiet(_ home: String) async -> Bool { false }
    func transport(_ home: String) async -> BackendCodeBackupTransport? {
      connected ? BackendCodeBackupLiveAccount.https(host: "github.com", home: home, token: "fixture-token") : nil
    }
  }
  private actor RecordingGit: BackendCodeBackupGitRunning {
    struct Call: Sendable { let arguments: [String]; let environment: [String: String] }
    var calls: [Call] = []
    let advertisement: String
    init(advertisement: String = "") { self.advertisement = advertisement }
    func run(cwd: String, arguments: [String], environment: [String: String], timeoutMilliseconds: Int, maximumBytes: Int) async throws -> BackendGitOutcome {
      calls.append(.init(arguments: arguments, environment: environment))
      let output = arguments.first == "ls-remote" ? advertisement : (arguments.first == "rev-parse" ? "sha1\n" : "")
      return .init(ok: true, stdout: output, stderr: "", missing: false, exitCode: 0, timedOut: false)
    }
  }

  private struct DirectoryBox {
    let url: URL
    init() throws {
      url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-b2-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    func remove() { try? FileManager.default.removeItem(at: url) }
  }
  private func makeDirectory(_ root: URL, _ name: String) throws -> URL {
    let url = root.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
  private func portable(_ segments: [String]) throws -> PortablePath {
    try .init(anchor: .project, projectId: "project", rootId: "root", segments: segments)
  }

  private func material(bytes: Data?, duplicate: Bool = false) throws -> ArrivalGitCaptureResult {
    let root = try PortablePath(anchor: .project, projectId: "project", rootId: "root")
    let filePath = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["file.txt"])
    let sha = CloudSecretsCrypto.hash(bytes ?? Data())
    let working = bytes.map { data in
      CloudArrivalRepositoryFacts.WorkingFile(recordId: "file-" + sha, path: filePath, sha256: sha,
        bytes: Int64(data.count), mode: 0o600, modifiedNanoseconds: 1_000_000_000, symlinkTarget: nil,
        tracked: true, staged: false, unstaged: true)
    }
    let history = ArrivalGitCaptureFile(entryId: "history", versionId: "original-history", role: .history,
      bytes: try .init(1), sha256: CloudSecretsCrypto.hash(Data([1])), prerequisites: [], full: true, storageClass: .secrets,
      slices: [.init(bundleId: "00000000-0000-4000-8000-000000000001", partNumber: 1, offset: try .init(0), length: try .init(1), sha256: CloudSecretsCrypto.hash(Data([1])))])
    let payload = try bytes.map { data in
      return try ArrivalGitCaptureFile(entryId: "file-" + sha, versionId: "original-file-" + sha, role: .workingFile,
        bytes: try .init(Int64(data.count)), sha256: sha, prerequisites: [], full: false, storageClass: .secrets,
        slices: data.isEmpty ? [] : [.init(bundleId: "00000000-0000-4000-8000-000000000002", partNumber: 1,
          offset: try .init(0), length: try .init(Int64(data.count)), sha256: sha)])
    }
    let head = CloudArrivalRepositoryFacts.Head(ref: "refs/heads/main", oid: ScannerFixture.oid("1"))
    return .init(facts: .init(repoId: "repository", projectId: "project", rootId: "root", path: root,
      objectFormat: "sha1", remotes: [], refs: [], head: head, stashes: [], worktrees: [.init(worktreeId: "tree", path: root,
        head: head, branch: head.ref, localRefs: [], indexEntries: [], workingFiles: working.map { [$0.recordId] } ?? [],
        deletedPaths: bytes == nil ? [filePath] : [], files: working.map { duplicate ? [$0, $0] : [$0] } ?? [], indexSha256: nil)],
      submodules: [], lfs: [], historyObjects: [], requiredObjectIds: [], snapshotId: "snapshot", parents: ["original-parent"], sourceStable: true),
      files: [history] + (payload.map { [$0] } ?? []))
  }

  private struct ScannerFixture: Sendable {
    static func oid(_ char: String) -> String { String(repeating: char, count: 40) }
    let remote: String
    let reachable: Bool
    let failFiles: Bool
    let linked: Bool
    let module: Bool
    init(remote: String = "https://github.com/owner/repo.git", reachable: Bool = false, failFiles: Bool = false, linked: Bool = false, module: Bool = false) {
      self.remote = remote; self.reachable = reachable; self.failFiles = failFiles; self.linked = linked; self.module = module
    }
    func capture(credential: @escaping @Sendable (String) async throws -> String = { _ in "reference" }) async throws -> CloudArrivalRepositoryFacts {
      let root = URL(fileURLWithPath: "/fixture/project")
      let ports = ArrivalRepositoryPorts(git: Git(remote: remote, linked: linked, module: module), files: Files(fail: failFiles), exportPath: { url in
        let suffix = String(url.path.dropFirst(root.path.count)).split(separator: "/").map(String.init)
        return try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: suffix)
      }, identity: { url in
        if url.path.contains("/.git/modules/") { return "durable-child-repository" }
        if url.path.hasSuffix(".git") { return "durable-repository" }
        return url.path.hasSuffix("linked") ? "durable-linked-worktree" : "durable-worktree"
      },
        credentialRef: credential, remoteReachable: { _, _ in reachable })
      return try await CloudArrivalRepository.captureFacts(.init(commonGitDirectory: root.appendingPathComponent(".git"), worktrees: [root]),
        projectId: "project", rootId: "root", snapshotId: "snapshot", ports: ports)
    }
    struct Files: ArrivalRepositoryFilePort {
      let fail: Bool
      func repositoryCandidates(in root: URL) async throws -> [URL] { [root] }
      func fact(at path: URL) async throws -> ArrivalRepositoryFileFact? {
        if fail { throw ArrivalRepositoryFailure.unavailable }
        return .init(sha256: String(repeating: "a", count: 64), blobSHA1: ScannerFixture.oid("9"),
          blobSHA256: String(repeating: "b", count: 64), bytes: 3, mode: 0o100644, modifiedNanoseconds: 1)
      }
      func lfsObjects(in commonGitDirectory: URL) async throws -> [CloudArrivalRepositoryFacts.LFS] {
        [.init(oid: String(repeating: "c", count: 64), size: 104_857_600, recordId: "large-lfs")]
      }
    }
    struct Git: ArrivalRepositoryGitPort {
      let remote: String
      let linked: Bool
      let module: Bool
      func run(at root: URL, arguments a: [String]) async throws -> ArrivalRepositoryCommandResult {
        var out = ""
        switch a.first {
        case "rev-parse":
          if a.contains("--git-common-dir") {
            out = root.path.hasSuffix("/module") ? "/fixture/project/.git/modules/module\n" : "/fixture/project/.git\n"
          }
          else if a.contains("--show-object-format") { out = "sha1\n" }
          else if a.contains("--is-bare-repository") { out = "false\n" }
          else if a.contains("--git-path") { out = "/fixture/project/.git/index\n" }
          else { out = ScannerFixture.oid("1") + "\n" }
        case "worktree":
          out = "worktree /fixture/project\0HEAD " + ScannerFixture.oid("1") + "\0\0"
          if linked { out += "worktree /fixture/project/linked\0HEAD " + ScannerFixture.oid("2") + "\0\0" }
        case "symbolic-ref": out = "refs/heads/main\n"
        case "for-each-ref":
          out = [("refs/heads/main", "1"), ("refs/heads/unpushed", "2"), ("refs/tags/v1", "3"), ("refs/stash", "4")]
            .map { $0.0 + "\0" + ScannerFixture.oid($0.1) + "\0\n" }.joined()
        case "reflog": out = ScannerFixture.oid("4") + "\0latest\0refs/stash@{2 +0000}\0" + ScannerFixture.oid("5") + "\0older\0refs/stash@{1 +0000}\0"
        case "rev-list": out = (a.last ?? "") + " " + ScannerFixture.oid("6") + " " + ScannerFixture.oid("7") + " " + ScannerFixture.oid("8") + "\n"
        case "config": out = "remote.origin.url\n" + remote + "\0"
        case "ls-files":
          if a.contains("--stage") {
            out = [1, 2, 3].map { "100644 " + ScannerFixture.oid(String($0)) + " " + String($0) + "\tconflict.txt\0  ctime: 1:0\n  mtime: 1:0\n  dev: 1 ino: 1\n  uid: 1 gid: 1\n  size: 3 flags: 0\n" }.joined()
            if module {
              out += "160000 " + ScannerFixture.oid("2") + " 0\tmodule\0  ctime: 1:0\n  mtime: 1:0\n  dev: 1 ino: 1\n  uid: 1 gid: 1\n  size: 0 flags: 0\n"
            }
          } else { out = "conflict.txt\0untracked.log\0" }
        case "diff": out = "conflict.txt\0"
        case "cat-file": out = a.contains("-s") ? "2048\n" : ""
        default: throw ArrivalRepositoryFailure.invalidMetadata
        }
        return .init(status: 0, bytes: Data(out.utf8))
      }
    }
  }
}
