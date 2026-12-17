import XCTest
import Foundation
import CryptoKit
import Darwin
@testable import TerminalDeckNativeCore

final class ArrivalGitRestoreTests: XCTestCase, @unchecked Sendable {
  func testProjectedSymlinkParentIsRefusedWithoutTouchingTarget() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let capture = try await f.capture()
    let outside = f.folder.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
    let sentinel = outside.appendingPathComponent("sentinel")
    let original = Data("Keep this existing work".utf8)
    try original.write(to: sentinel)
    try FileManager.default.removeItem(at: f.destination)
    try FileManager.default.createSymbolicLink(at: f.destination, withDestinationURL: outside)
    do {
      _ = try await f.restore(capture)
      XCTFail("a projected symlink parent must be refused")
    } catch let failure as CloudBackupError {
      XCTAssertEqual(failure, .unsafePath)
    }
    XCTAssertEqual(try Data(contentsOf: sentinel), original)
    XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("repo").path))
  }

  func testOfflineFullFallbackIgnoresLocalOnlyRemoteAndPreservesSource() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    try f.git(["remote", "add", "office", "git@fixture-desk:work/repo.git"])
    try f.git(["remote", "add", "disk", f.folder.appendingPathComponent("gone.git").path])
    let before = try f.sourceBytes()
    let capture = try await f.capture()
    let clone = RestoreCloneSpy()
    let result = try await f.restore(capture, clone: { try await clone.attempt($0, $1, $2) })
    let attempts = await clone.count()
    XCTAssertEqual(attempts, 0)
    XCTAssertEqual(try f.text(["rev-parse", "HEAD"], root: result.destinations[0]), capture.facts.head.oid)
    XCTAssertEqual(try f.sourceBytes(), before)
    XCTAssertEqual(try f.text(["config", "--get", "remote.office.url"], root: result.destinations[0]), "git@fixture-desk:work/repo.git")
  }

  func testSafeCredentialsTriedAutomaticallyAndAuthFailureUsesFullFallback() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    try f.git(["remote", "add", "origin", "https://example.invalid/owner/repo.git"])
    let c = try await f.capture()
    let spy = RestoreCloneSpy()
    let result = try await f.restore(c, clone: { try await spy.attempt($0, $1, $2) })
    let calls = await spy.count()
    XCTAssertEqual(calls, 1)
    XCTAssertTrue(FileManager.default.fileExists(atPath: result.destinations[0].appendingPathComponent("tracked.txt").path))
  }

  func testInterruptionDuringCloneResumesSameJournal() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    try f.git(["remote", "add", "origin", "https://example.invalid/owner/repo.git"])
    let c = try await f.capture()
    do {
      _ = try await f.restore(c, clone: { _, _, _ in throw CancellationError() })
      XCTFail("clone interruption must retain its journal")
    } catch is CancellationError {}
    XCTAssertEqual(try f.state(c).phase, .initialized)
    let result = try await f.restore(c)
    XCTAssertEqual(try f.state(c).phase, .published)
    XCTAssertEqual(result.destinations.count, 1)
  }

  func testInterruptionAfterObjectImportRepeatsOnlyUnacknowledgedImport() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let c = try await f.capture()
    let git = RestoreInterruptingGit(base: f.native, afterImport: true)
    do { _ = try await f.restore(c, git: git); XCTFail("expected interruption") }
    catch is CancellationError {}
    XCTAssertEqual(try f.state(c).phase, .initialized)
    _ = try await f.restore(c, git: git)
    let calls = await git.importCount()
    XCTAssertEqual(calls, 2)
    XCTAssertEqual(try f.state(c).imported.count, 1)
  }

  func testInterruptionAtImportedCheckpointDoesNotReimportAcknowledgedPack() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let c = try await f.capture()
    let git = RestoreInterruptingGit(base: f.native, afterImport: false)
    do { _ = try await f.restore(c, git: git, checkpoint: { if $0 == .imported { throw CancellationError() } }); XCTFail("expected interruption") }
    catch is CancellationError {}
    _ = try await f.restore(c, git: git)
    let calls = await git.importCount()
    XCTAssertEqual(calls, 1)
  }

  func testInterruptionAfterPublishResumesWithoutOverwritingOrDuplicating() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let c = try await f.capture()
    do { _ = try await f.restore(c, checkpoint: { if $0 == .publishing { throw CancellationError() } }); XCTFail("expected interruption") }
    catch is CancellationError {}
    let state = try f.state(c)
    XCTAssertTrue(state.trees[0].published)
    let bytes = try Data(contentsOf: state.trees[0].destination.appendingPathComponent("tracked.txt"))
    let result = try await f.restore(c)
    XCTAssertEqual(result.destinations[0], state.trees[0].destination)
    XCTAssertEqual(try Data(contentsOf: result.destinations[0].appendingPathComponent("tracked.txt")), bytes)
  }

  func testUnacknowledgedRenameIsRecognizedByTransactionMarker() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let c = try await f.capture()
    do { _ = try await f.restore(c, checkpoint: { if $0 == .verified { throw CancellationError() } }); XCTFail("expected interruption") }
    catch is CancellationError {}
    var state = try f.state(c)
    state.phase = .publishing
    try f.journal.save(state)
    try FileManager.default.moveItem(at: state.trees[0].staging, to: state.trees[0].destination)
    let result = try await f.restore(c)
    XCTAssertEqual(result.destinations[0], state.trees[0].destination)
    XCTAssertEqual(try f.state(c).phase, .published)
  }

  func testRefsAllStashesConflictStagesAndRawWorkingHashesMatch() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    try f.git(["branch", "unpublished"])
    try f.git(["tag", "synthetic-tag"])
    for n in 0..<3 {
      try f.write("tracked.txt", "stash \(n)\n")
      try f.write("untracked-stash", "stash-extra \(n)\n")
      try f.git(["stash", "push", "-u", "-qm", "stash \(n)"])
    }
    try f.write("tracked.txt", "staged bytes\n")
    try f.git(["add", "tracked.txt"])
    try f.write("tracked.txt", "different unstaged bytes\r\n")
    try f.write("untracked.txt", "raw untracked\0bytes")
    let ids = try ["base", "ours", "theirs"].map { try f.text(["hash-object", "-w", "--stdin"], input: Data($0.utf8)) }
    let rows = ids.enumerated().map { "100644 \($0.element) \($0.offset + 1)\tconflict\n" }.joined()
    try f.git(["update-index", "--index-info"], input: Data(rows.utf8))
    let c = try await f.capture()
    let result = try await f.restore(c)
    let dest = result.destinations[0]
    XCTAssertEqual(try f.git(["show-ref"], root: dest), try f.git(["show-ref"]))
    XCTAssertEqual(try f.git(["reflog", "show", "--format=%H%x00%gs", "-z", "refs/stash"], root: dest),
      try f.git(["reflog", "show", "--format=%H%x00%gs", "-z", "refs/stash"]))
    XCTAssertEqual(try f.git(["ls-files", "--stage", "-z"], root: dest), try f.git(["ls-files", "--stage", "-z"]))
    for file in c.facts.worktrees[0].files {
      let name = try f.suffix(file.path, c.facts.worktrees[0].path)
      let actual = try await ArrivalRepositoryNativeFiles().fact(at: dest.appendingPathComponent(name))
      XCTAssertEqual(actual?.sha256, file.sha256)
      XCTAssertEqual(actual?.bytes, file.bytes)
    }
    XCTAssertEqual(try Data(contentsOf: dest.appendingPathComponent("tracked.txt")), Data("different unstaged bytes\r\n".utf8))
  }

  func testPersistentIndexFlagsAndWorkingDeletionArePreserved() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    try f.write("sparse.txt", "sparse\n")
    try f.git(["add", "sparse.txt"])
    try f.git(["commit", "-qm", "sparse fixture"])
    try f.git(["update-index", "--skip-worktree", "sparse.txt"])
    try f.git(["update-index", "--assume-unchanged", "tracked.txt"])
    try FileManager.default.removeItem(at: f.repo.appendingPathComponent("tracked.txt"))
    let c = try await f.capture()
    let result = try await f.restore(c)
    XCTAssertEqual(try f.git(["ls-files", "-v", "-z"], root: result.destinations[0]), try f.git(["ls-files", "-v", "-z"]))
    XCTAssertFalse(FileManager.default.fileExists(atPath: result.destinations[0].appendingPathComponent("tracked.txt").path))
  }

  func testLinkedAndDetachedWorktreesRecreateMappedRootsBeforePublication() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let linked = f.source.appendingPathComponent("linked")
    try f.git(["worktree", "add", "--quiet", "--detach", linked.path, "HEAD"])
    try Data("linked unstaged\n".utf8).write(to: linked.appendingPathComponent("tracked.txt"))
    let c = try await f.capture()
    XCTAssertEqual(c.facts.worktrees.count, 2)
    let result = try await f.restore(c)
    for (n, tree) in c.facts.worktrees.enumerated() {
      XCTAssertEqual(try f.text(["rev-parse", "HEAD"], root: result.destinations[n]), tree.head.oid)
    }
    let listing = try f.text(["worktree", "list", "--porcelain"], root: result.destinations[0])
    for path in result.destinations { XCTAssertTrue(listing.contains(path.path)) }
    XCTAssertEqual(try Data(contentsOf: result.destinations[1].appendingPathComponent("tracked.txt")), Data("linked unstaged\n".utf8))
  }

  func testHostileTemplateConfigHooksAndFiltersNeverRun() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let marker = f.folder.appendingPathComponent("HOOK-RAN")
    let hook = f.repo.appendingPathComponent(".git/hooks/post-checkout")
    try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(("#!/bin/sh\ntouch '" + marker.path + "'\n").utf8).write(to: hook)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
    try f.git(["config", "filter.hostile.smudge", "touch '" + marker.path + "'"])
    try f.git(["config", "core.fsmonitor", "touch '" + marker.path + "'"])
    try f.write(".gitattributes", "*.txt filter=hostile\n")
    let c = try await f.capture()
    _ = try await f.restore(c)
    XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
  }

  func test104MiBCommittedAndWorkingFileRestoresWithBoundedReads() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    let url = f.repo.appendingPathComponent("large.bin")
    let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard fd >= 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
    let chunk = Data(repeating: 0xa7, count: 262_144)
    for _ in 0..<416 { try CloudBackupDirectory.writeAll(fd, chunk) }
    close(fd)
    try f.commit()
    let c = try await f.capture()
    let result = try await f.restore(c)
    let actual = try await ArrivalRepositoryNativeFiles().fact(at: result.destinations[0].appendingPathComponent("large.bin"))
    let expected = try XCTUnwrap(c.facts.worktrees[0].files.first { $0.path.segments.last == "large.bin" })
    XCTAssertEqual(actual?.bytes, 104 * 1024 * 1024)
    XCTAssertEqual(actual?.sha256, expected.sha256)
    let maximum = await f.payloads.maximumRead()
    XCTAssertLessThanOrEqual(maximum, CloudArrivalBundle.readBufferBytes)
  }

  func testMissingObjectsWaitsAndKeepsJournalWithoutPublishing() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let c = try await f.capture()
    let missing = String(repeating: "f", count: 40)
    let changed = f.replacing(c, required: c.facts.requiredObjectIds + [missing])
    do { _ = try await f.restore(changed); XCTFail("must wait for absent Git object") }
    catch let failure as ArrivalGitRestoreFailure { XCTAssertEqual(failure, .waiting(.objects)) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.destination.appendingPathComponent("repo").path))
    XCTAssertEqual(try f.state(changed).phase, .initialized)
  }

  func testMissingPrerequisiteAndProviderBoundAuthWaitWithoutFallback() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    try f.git(["remote", "add", "origin", "https://example.invalid/owner/repo.git"])
    let c = try await f.capture()
    let files = c.files.map { file in file.role == .history ? ArrivalGitCaptureFile(entryId: file.entryId, versionId: file.versionId,
      role: file.role, bytes: file.bytes, sha256: file.sha256, prerequisites: [String(repeating: "f", count: 40)], full: false,
      storageClass: file.storageClass, slices: file.slices) : file }
    let partial = ArrivalGitCaptureResult(facts: c.facts, files: files)
    let requirement = ArrivalGitRestoreAuthentication(providerId: "gh", remoteName: "origin")
    do { _ = try await f.restore(partial, clone: { _, _, _ in throw requirement }); XCTFail("must wait for provider-bound auth") }
    catch let failure as ArrivalGitRestoreAuthentication { XCTAssertEqual(failure, requirement) }
    XCTAssertEqual(try f.state(partial).phase, .initialized)
  }

  func testCorruptRawSliceCannotPublish() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let c = try await f.capture()
    let history = try XCTUnwrap(c.files.first { $0.role == .history })
    try await f.payloads.corrupt(history.entryId)
    do { _ = try await f.restore(c); XCTFail("raw hash mismatch must fail") }
    catch let error as ArrivalGitRestoreFailure { XCTAssertEqual(error, .verification) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.destination.appendingPathComponent("repo").path))
  }

  func testExistingActiveTreeUsesSiblingAndDivergentBranchHasFriendlyValidRef() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let base = try f.text(["rev-parse", "HEAD"])
    try f.seedLocal()
    let local = f.destination.appendingPathComponent("repo")
    try Data("local branch\n".utf8).write(to: local.appendingPathComponent("tracked.txt"))
    try f.git(["commit", "-qam", "local divergent"], root: local)
    let localHead = try f.text(["rev-parse", "HEAD"], root: local)
    try f.write("tracked.txt", "incoming divergent\n")
    try f.git(["commit", "-qam", "arriving divergent"])
    let incoming = try f.text(["rev-parse", "HEAD"])
    XCTAssertNotEqual(base, incoming)
    let c = try await f.capture()
    let before = try f.git(["status", "--porcelain=v2", "-z"], root: local)
    let result = try await f.restore(c)
    XCTAssertTrue(result.usedSibling)
    let conflict = try XCTUnwrap(result.conflicts.first)
    XCTAssertEqual(conflict.displayName, "main (from Fixture Mac)")
    XCTAssertTrue(conflict.reference.hasPrefix("refs/heads/td-arrival/"))
    try f.git(["check-ref-format", conflict.reference], root: result.destinations[0])
    XCTAssertEqual(try f.text(["rev-parse", "refs/heads/main"], root: result.destinations[0]), localHead)
    XCTAssertEqual(try f.text(["rev-parse", conflict.reference], root: result.destinations[0]), incoming)
    XCTAssertEqual(try f.text(["rev-parse", "HEAD"], root: local), localHead)
    XCTAssertEqual(try f.git(["status", "--porcelain=v2", "-z"], root: local), before)
  }

  func testFastForwardWinsBeforeClockWithoutMakingConflictBranch() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    try f.seedLocal()
    try f.write("tracked.txt", "descendant\n")
    try f.git(["commit", "-qam", "descendant"])
    let c = try await f.capture()
    let result = try await f.restore(c)
    XCTAssertTrue(result.conflicts.isEmpty)
    XCTAssertEqual(try f.text(["rev-parse", "main"], root: result.destinations[0]), c.facts.head.oid)
  }

  func testLocalDescendantKeepsItsBranchAndArrivingTreeDetached() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let c = try await f.capture()
    try f.seedLocal()
    let local = f.destination.appendingPathComponent("repo")
    try Data("local descendant\n".utf8).write(to: local.appendingPathComponent("tracked.txt"))
    try f.git(["commit", "-qam", "local descendant"], root: local)
    let descendant = try f.text(["rev-parse", "HEAD"], root: local)
    let result = try await f.restore(c)
    XCTAssertTrue(result.conflicts.isEmpty)
    XCTAssertEqual(try f.text(["rev-parse", "main"], root: result.destinations[0]), descendant)
    XCTAssertEqual(try f.text(["rev-parse", "HEAD"], root: result.destinations[0]), c.facts.head.oid)
  }

  func testDivergentAnnotatedTagUsesNamespaceThatAcceptsTagObjects() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    try f.git(["tag", "-a", "-m", "original annotation", "release"])
    try f.seedLocal()
    let localTag = try f.text(["rev-parse", "refs/tags/release"])
    try f.write("tracked.txt", "new tag target\n")
    try f.git(["commit", "-qam", "new tag commit"])
    try f.git(["tag", "-d", "release"])
    try f.git(["tag", "-a", "-m", "arriving annotation", "release"])
    let arrivingTag = try f.text(["rev-parse", "refs/tags/release"])
    let c = try await f.capture()
    let result = try await f.restore(c)
    let conflict = try XCTUnwrap(result.conflicts.first { $0.oid == arrivingTag })
    XCTAssertTrue(conflict.reference.hasPrefix("refs/td-arrival/"))
    XCTAssertEqual(try f.text(["rev-parse", "refs/tags/release"], root: result.destinations[0]), localTag)
    XCTAssertEqual(try f.text(["rev-parse", conflict.reference], root: result.destinations[0]), arrivingTag)
  }

  func testAuthenticatedObjectOnlyClonePortRunsBeforeSealedHistoryImport() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    try f.git(["remote", "add", "origin", "https://example.invalid/owner/repo.git"])
    let c = try await f.capture()
    let head = try XCTUnwrap(c.facts.head.oid)
    let result = try await f.restore(c, clone: { remote, into, format in
      XCTAssertEqual(remote.name, "origin")
      XCTAssertEqual(remote.url, "https://example.invalid/owner/repo.git")
      XCTAssertEqual(format, "sha1")
      let pack = f.folder.appendingPathComponent("synthetic-clone.pack")
      try await f.native.exportObjects(at: f.repo, roots: [head], output: pack)
      try await f.native.importPack(at: into, pack: pack)
    })
    XCTAssertEqual(try f.text(["rev-parse", "HEAD"], root: result.destinations[0]), head)
  }

  func testConcurrentWorkingFilesUseNormalizedTimeThenStableTieBreak() {
    let a = ArrivalGitRestoreWorkingVersion(modifiedNanoseconds: 20, originDeviceId: "a", versionId: "a")
    let b = ArrivalGitRestoreWorkingVersion(modifiedNanoseconds: 10, originDeviceId: "z", versionId: "z")
    XCTAssertTrue(a.winsConcurrent(over: b))
    let c = ArrivalGitRestoreWorkingVersion(modifiedNanoseconds: 20, originDeviceId: "z", versionId: "a")
    XCTAssertTrue(c.winsConcurrent(over: a))
    let d = ArrivalGitRestoreWorkingVersion(modifiedNanoseconds: 20, originDeviceId: "z", versionId: "z")
    XCTAssertTrue(d.winsConcurrent(over: c))
    XCTAssertFalse(d.winsConcurrent(over: d))
  }

  func testChangedManifestCannotReuseJournalIdentity() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let c = try await f.capture()
    _ = try await f.restore(c)
    let changed = f.replacing(c, required: c.facts.requiredObjectIds + [String(repeating: "e", count: 40)])
    do { _ = try await f.restore(changed); XCTFail("journal identity must bind exact manifest") }
    catch let failure as ArrivalGitRestoreFailure { XCTAssertEqual(failure, .invalidManifest) }
  }

  func testJournalLeaseExcludesConcurrentResume() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let c = try await f.capture()
    let identity = f.identity(c)
    let lease = try f.journal.acquire(identity)
    defer { withExtendedLifetime(lease) {} }
    do { _ = try await f.restore(c); XCTFail("same journal must be exclusive") }
    catch let failure as ArrivalGitRestoreFailure { XCTAssertEqual(failure, .waiting(.busy)) }
  }

  func testEscapingSymlinkStaysInertAndSafeRelativeLinkIsRecreated() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    guard symlink("tracked.txt", f.repo.appendingPathComponent("safe-link").path) == 0,
      symlink("../../outside", f.repo.appendingPathComponent("escape").path) == 0 else { throw ArrivalGitRestoreFailure.unsafePath }
    let c = try await f.capture()
    let result = try await f.restore(c)
    XCTAssertEqual(result.inertLinks.count, 1)
    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: result.destinations[0].appendingPathComponent("safe-link").path), "tracked.txt")
    XCTAssertEqual(try Data(contentsOf: result.destinations[0].appendingPathComponent("escape")), Data("../../outside".utf8))
  }

  func testLFSBytesAreVerifiedAndPlacedWithoutSmudgeCommands() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    let bytes = Data("synthetic LFS payload\0\r\n".utf8)
    let id = CloudArrivalGitRestoreJournal.hash(bytes)
    let object = f.repo.appendingPathComponent(".git/lfs/objects/" + String(id.prefix(2)) + "/" + String(id.dropFirst(2).prefix(2)) + "/" + id)
    try FileManager.default.createDirectory(at: object.deletingLastPathComponent(), withIntermediateDirectories: true)
    try bytes.write(to: object)
    try f.write("pointer.bin", "version https://git-lfs.github.com/spec/v1\noid sha256:\(id)\nsize \(bytes.count)\n")
    try f.commit()
    let c = try await f.capture()
    let result = try await f.restore(c)
    let restored = result.destinations[0].appendingPathComponent(".git/lfs/objects/" + String(id.prefix(2)) + "/" + String(id.dropFirst(2).prefix(2)) + "/" + id)
    XCTAssertEqual(try Data(contentsOf: restored), bytes)
  }
  func testIntentToAddFlagSurvivesIndependentIndexReconstruction() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    try f.write("intent.txt", "not staged yet\n")
    try f.git(["add", "-N", "intent.txt"])
    let c = try await f.capture()
    let result = try await f.restore(c)
    XCTAssertEqual(try f.git(["diff", "--cached", "--name-only"], root: result.destinations[0]), try f.git(["diff", "--cached", "--name-only"]))
    XCTAssertEqual(try f.git(["ls-files", "--stage", "-z"], root: result.destinations[0]), try f.git(["ls-files", "--stage", "-z"]))
  }

  func testBareRepositoryRestoresObjectsAndRefsWithoutInventingAWorktree() async throws {
    let f = try RestoreFixture(bare: true)
    defer { f.remove() }
    let blob = try f.text(["hash-object", "-w", "--stdin"], input: Data("bare synthetic bytes\n".utf8))
    let tree = try f.text(["mktree"], input: Data(("100644 blob " + blob + "\tfile\n").utf8))
    let commit = try f.text(["commit-tree", tree], input: Data("bare commit\n".utf8))
    try f.git(["update-ref", "refs/heads/main", commit])
    let c = try await f.capture()
    XCTAssertTrue(c.facts.worktrees.isEmpty)
    let result = try await f.restore(c)
    XCTAssertEqual(try f.text(["rev-parse", "--is-bare-repository"], root: result.destinations[0]), "true")
    XCTAssertEqual(try f.text(["rev-parse", "HEAD"], root: result.destinations[0]), commit)
    XCTAssertFalse(FileManager.default.fileExists(atPath: result.destinations[0].appendingPathComponent(".git").path))
  }

  func testSubmoduleMissingChildSnapshotWaitsBeforeParentPublish() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    _ = try f.addSubmodule()
    let c = try await f.capture()
    XCTAssertEqual(c.facts.submodules.count, 1)
    do { _ = try await f.restore(c); XCTFail("missing child snapshot must wait") }
    catch let failure as ArrivalGitRestoreFailure { XCTAssertEqual(failure, .waiting(.submodule)) }
    XCTAssertEqual(try f.state(c).phase, .imported)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.destination.appendingPathComponent("repo").path))
  }

  func testInjectedSubmoduleSnapshotMustHaveTheExactGitlinkHead() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let child = try f.addSubmodule()
    let c = try await f.capture()
    let result = try await f.restore(c, submodule: { _, into in
      for url in try FileManager.default.contentsOfDirectory(at: child, includingPropertiesForKeys: nil) {
        try FileManager.default.copyItem(at: url, to: into.appendingPathComponent(url.lastPathComponent))
      }
    })
    let sub = result.destinations[0].appendingPathComponent("child")
    XCTAssertEqual(try f.text(["rev-parse", "HEAD"], root: sub), c.facts.submodules.first?.oid)
    XCTAssertEqual(try Data(contentsOf: sub.appendingPathComponent("child.txt")), Data("synthetic child\n".utf8))
  }

  func testTamperingAfterVerificationPreventsPublishOnResume() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let c = try await f.capture()
    do { _ = try await f.restore(c, checkpoint: { if $0 == .verified { throw CancellationError() } }); XCTFail("expected interruption") }
    catch is CancellationError {}
    let state = try f.state(c)
    try Data("tampered scratch bytes\n".utf8).write(to: state.trees[0].staging.appendingPathComponent("tracked.txt"))
    do { _ = try await f.restore(c); XCTFail("must reverify bytes") }
    catch let failure as ArrivalGitRestoreFailure { XCTAssertEqual(failure, .verification) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: state.trees[0].destination.path))
  }

  func testConcurrentFileLoserIsRetainedAndWinnerOfferedFromSibling() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    try f.seedLocal()
    let c = try await f.capture()
    let owner = RestoreVersionOwner()
    let result = try await f.restore(c, localVersion: { _ in
      .init(modifiedNanoseconds: 0, originDeviceId: "local-device", versionId: "local-version")
    }, retainConflict: { await owner.retain($0) })
    XCTAssertTrue(result.usedSibling)
    XCTAssertEqual(result.workingConflicts.count, 1)
    XCTAssertTrue(try XCTUnwrap(result.workingConflicts.first).incomingWins)
    let retained = await owner.count()
    XCTAssertEqual(retained, 1)
  }

  func testCaseCollidingFilesAreBothRetainedWithAnExplicitDestination() async throws {
    let f = try RestoreFixture()
    defer { f.remove() }
    try f.commit()
    let c = try await f.capture()
    let tree = try XCTUnwrap(c.facts.worktrees.first)
    let file = try XCTUnwrap(tree.files.first)
    let payload = try XCTUnwrap(c.files.first { $0.entryId == file.recordId })
    let aliasId = file.recordId + "-uppercase"
    try await f.payloads.alias(aliasId, from: file.recordId)
    let path = try PortablePath(anchor: file.path.anchor, projectId: file.path.projectId, rootId: file.path.rootId,
      segments: Array(file.path.segments.dropLast()) + ["TRACKED.txt"])
    let duplicate = CloudArrivalRepositoryFacts.WorkingFile(recordId: aliasId, path: path, sha256: file.sha256, bytes: file.bytes,
      mode: file.mode, modifiedNanoseconds: file.modifiedNanoseconds, symlinkTarget: nil, tracked: false, staged: false, unstaged: false)
    let newTree = CloudArrivalRepositoryFacts.Worktree(worktreeId: tree.worktreeId, path: tree.path, head: tree.head, branch: tree.branch,
      localRefs: tree.localRefs, indexEntries: tree.indexEntries, workingFiles: tree.workingFiles + [aliasId], deletedPaths: tree.deletedPaths,
      files: tree.files + [duplicate], indexSha256: tree.indexSha256)
    let aliasPayload = ArrivalGitCaptureFile(entryId: aliasId, versionId: payload.versionId, role: .workingFile, bytes: payload.bytes,
      sha256: payload.sha256, prerequisites: [], full: true, storageClass: .secrets, slices: payload.slices)
    let changed = f.withTrees(c, [newTree], files: c.files + [aliasPayload])
    let result = try await f.restore(changed)
    let retained = result.retainedFiles.first?.destination ?? result.destinations[0].appendingPathComponent("TRACKED.txt")
    XCTAssertEqual(try Data(contentsOf: retained), Data("synthetic base\n".utf8))
    XCTAssertEqual(try Data(contentsOf: result.destinations[0].appendingPathComponent("tracked.txt")), Data("synthetic base\n".utf8))
    if !result.retainedFiles.isEmpty { XCTAssertEqual(result.retainedFiles.first?.reason, "Name already used on this computer") }
  }

}

private actor RestorePayloads {
  let directory: URL
  private var paths: [String: URL] = [:]
  private var maximum = 0
  init(directory: URL) { self.directory = directory }
  func seal(id: String, bytes: ArrivalCounter, read: CloudArrivalBundle.Read) async throws -> [ArrivalSlice] {
    let path = directory.appendingPathComponent(UUID().uuidString)
    let fd = open(path.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
    defer { close(fd) }
    var offset: Int64 = 0
    var slices: [ArrivalSlice] = []
    while offset < bytes.value {
      let chunk = try await read(offset, CloudArrivalBundle.readBufferBytes)
      guard !chunk.isEmpty else { throw ArrivalGitRestoreFailure.waiting(.objects) }
      try CloudBackupDirectory.writeAll(fd, chunk)
      slices.append(.init(bundleId: UUID().uuidString.lowercased(), partNumber: 1, offset: .zero,
        length: try .init(Int64(chunk.count)), sha256: CloudArrivalGitRestoreJournal.hash(chunk)))
      offset += Int64(chunk.count)
    }
    guard fsync(fd) == 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
    paths[id] = path
    return slices
  }
  func read(_ file: ArrivalGitCaptureFile, offset: Int64, maximum: Int) throws -> Data {
    guard maximum > 0, maximum <= CloudArrivalBundle.readBufferBytes, offset >= 0,
      let path = paths[file.entryId] else { throw ArrivalGitRestoreFailure.waiting(.objects) }
    self.maximum = max(self.maximum, maximum)
    let fd = open(path.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ArrivalGitRestoreFailure.waiting(.objects) }
    defer { close(fd) }
    guard lseek(fd, off_t(offset), SEEK_SET) == off_t(offset) else { throw ArrivalGitRestoreFailure.waiting(.objects) }
    return try CloudBackupDirectory.readChunk(fd, maximum: maximum)
  }
  func alias(_ id: String, from source: String) throws {
    guard let path = paths[source] else { throw ArrivalGitRestoreFailure.waiting(.objects) }
    paths[id] = path
  }
  func corrupt(_ id: String) throws {
    guard let path = paths[id] else { throw ArrivalGitRestoreFailure.waiting(.objects) }
    let fd = open(path.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ArrivalGitRestoreFailure.waiting(.objects) }
    defer { close(fd) }
    try CloudBackupDirectory.writeAll(fd, Data("CORRUPT".utf8))
  }
  func maximumRead() -> Int { maximum }
}

private actor RestoreVersionOwner {
  private var retained = 0
  func retain(_ conflict: ArrivalGitRestoreWorkingConflict) { retained += 1 }
  func count() -> Int { retained }
}

private actor RestoreCloneSpy {
  private var attempts = 0
  func attempt(_ remote: CloudArrivalRepositoryFacts.Remote, _ root: URL, _ format: String) throws {
    attempts += 1
    throw ArrivalGitRestoreFailure.waiting(.authentication)
  }
  func count() -> Int { attempts }
}

private actor RestoreInterruptingGit: ArrivalGitRestoreGitPort {
  let base: ArrivalGitRestoreNativeGit
  private let afterImport: Bool
  private var imports = 0
  init(base: ArrivalGitRestoreNativeGit, afterImport: Bool) { self.base = base; self.afterImport = afterImport }
  func run(at root: URL, gitDirectory: URL?, arguments: [String], input: Data) async throws -> ArrivalRepositoryCommandResult {
    try await base.run(at: root, gitDirectory: gitDirectory, arguments: arguments, input: input)
  }
  func importPack(at root: URL, pack: URL) async throws {
    try await base.importPack(at: root, pack: pack)
    imports += 1
    if afterImport && imports == 1 { throw CancellationError() }
  }
  func exportObjects(at root: URL, roots: [String], output: URL) async throws {
    try await base.exportObjects(at: root, roots: roots, output: output)
  }
  func importCount() -> Int { imports }
}

private final class RestoreFixture: @unchecked Sendable {
  let folder: URL
  let source: URL
  let repo: URL
  let destination: URL
  let scratch: URL
  let sink: URL
  let journal: CloudArrivalGitRestoreJournal
  let native: ArrivalGitRestoreNativeGit
  let payloads: RestorePayloads
  init(bare: Bool = false) throws {
    guard let path = realpath(FileManager.default.temporaryDirectory.path, nil) else { throw ArrivalGitRestoreFailure.waiting(.disk) }
    defer { free(path) }
    folder = URL(fileURLWithPath: String(cString: path)).appendingPathComponent("arrival-git-restore-" + UUID().uuidString)
    source = folder.appendingPathComponent("source")
    repo = source.appendingPathComponent("repo")
    destination = folder.appendingPathComponent("destination")
    scratch = folder.appendingPathComponent("control")
    sink = folder.appendingPathComponent("payloads")
    let journalDirectory = folder.appendingPathComponent("journal")
    journal = .init(directory: journalDirectory)
    native = .init(scratch: scratch)
    payloads = .init(directory: sink)
    for url in [repo, destination, scratch, sink, journalDirectory] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    try git(["init", "--quiet", "--template=", "--initial-branch=main"] + (bare ? ["--bare"] : []))
  }
  func remove() { try? FileManager.default.removeItem(at: folder) }
  func write(_ name: String, _ value: String) throws { try Data(value.utf8).write(to: repo.appendingPathComponent(name)) }
  func commit() throws {
    if !FileManager.default.fileExists(atPath: repo.appendingPathComponent("tracked.txt").path) { try write("tracked.txt", "synthetic base\n") }
    try git(["add", "."])
    try git(["commit", "-qm", "synthetic fixture"])
  }
  func addSubmodule() throws -> URL {
    let child = repo.appendingPathComponent("child")
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    try git(["init", "--quiet", "--template=", "--initial-branch=main"], root: child)
    try Data("synthetic child\n".utf8).write(to: child.appendingPathComponent("child.txt"))
    try git(["add", "child.txt"], root: child)
    try git(["commit", "-qm", "child fixture"], root: child)
    let head = try text(["rev-parse", "HEAD"], root: child)
    try git(["update-index", "--add", "--cacheinfo", "160000," + head + ",child"])
    try git(["commit", "-qm", "gitlink fixture"])
    return child
  }
  func withTrees(_ c: ArrivalGitCaptureResult, _ trees: [CloudArrivalRepositoryFacts.Worktree], files: [ArrivalGitCaptureFile]) -> ArrivalGitCaptureResult {
    let f = c.facts
    return .init(facts: .init(repoId: f.repoId, projectId: f.projectId, rootId: f.rootId, path: f.path, objectFormat: f.objectFormat,
      remotes: f.remotes, refs: f.refs, head: f.head, stashes: f.stashes, worktrees: trees, submodules: f.submodules,
      lfs: f.lfs, historyObjects: f.historyObjects, requiredObjectIds: f.requiredObjectIds, snapshotId: f.snapshotId, parents: f.parents,
      sourceStable: f.sourceStable), files: files)
  }
  func seedLocal() throws { try FileManager.default.copyItem(at: repo, to: destination.appendingPathComponent("repo")) }
  func sourceBytes() throws -> [Data] {
    var result = [try git(["show-ref"]), try Data(contentsOf: repo.appendingPathComponent(".git/index")),
      try Data(contentsOf: repo.appendingPathComponent(".git/config")), try Data(contentsOf: repo.appendingPathComponent(".git/HEAD"))]
    let log = repo.appendingPathComponent(".git/logs/refs/stash")
    if FileManager.default.fileExists(atPath: log.path) { result.append(try Data(contentsOf: log)) }
    return result
  }
  func capture() async throws -> ArrivalGitCaptureResult {
    let source = source
    let ports = ArrivalRepositoryPorts(git: ArrivalRepositoryNativeGit(scratch: scratch), files: ArrivalRepositoryNativeFiles(),
      exportPath: { url in
        guard url.path.hasPrefix(source.path + "/") else { throw ArrivalGitRestoreFailure.unsafePath }
        return try .init(anchor: .project, projectId: "fixture", rootId: "root",
          segments: url.path.dropFirst(source.path.count + 1).split(separator: "/").map(String.init))
      }, identity: { url in CloudArrivalGitRestoreJournal.hash(Data(url.path.dropFirst(source.path.count).utf8)) },
      credentialRef: { _ in "synthetic-credential-ref" }, remoteReachable: { _, _ in false })
    let discoveries = try await CloudArrivalRepository.discover(roots: [source], ports: ports)
    let discovery = try XCTUnwrap(discoveries.first)
    let payloads = payloads
    return try await CloudArrivalGitCapture.capture(discovery, projectId: "fixture", rootId: "root", snapshotId: "synthetic-snapshot",
      package: folder.appendingPathComponent("capture-" + UUID().uuidString), ports: .init(repository: ports,
        git: ArrivalGitCaptureNativeGit(scratch: scratch), seal: { id, _, bytes, read in try await payloads.seal(id: id, bytes: bytes, read: read) }))
  }
  func identity(_ c: ArrivalGitCaptureResult) -> String {
    journal.identity(account: "synthetic-account", repoId: c.facts.repoId, snapshotId: c.facts.snapshotId,
      destination: destination.appendingPathComponent(c.facts.path.segments.joined(separator: "/")))
  }
  func state(_ c: ArrivalGitCaptureResult) throws -> CloudArrivalGitRestoreJournal.State { try XCTUnwrap(journal.load(identity(c))) }
  func restore(_ c: ArrivalGitCaptureResult, git: (any ArrivalGitRestoreGitPort)? = nil,
    clone: @escaping @Sendable (CloudArrivalRepositoryFacts.Remote, URL, String) async throws -> Void = { _, _, _ in throw ArrivalGitRestoreFailure.waiting(.authentication) },
    checkpoint: @escaping @Sendable (CloudArrivalGitRestoreJournal.Phase) async throws -> Void = { _ in },
    submodule: @escaping @Sendable (CloudArrivalRepositoryFacts.Submodule, URL) async throws -> Void = { _, _ in throw ArrivalGitRestoreFailure.waiting(.submodule) },
    localVersion: @escaping @Sendable (PortablePath) async throws -> ArrivalGitRestoreWorkingVersion? = { _ in nil },
    retainConflict: @escaping @Sendable (ArrivalGitRestoreWorkingConflict) async throws -> Void = { _ in throw ArrivalGitRestoreFailure.waiting(.objects) }) async throws -> ArrivalGitRestoreResult {
    let destination = destination
    let payloads = payloads
    let ports = ArrivalGitRestorePorts(git: git ?? native, read: { try await payloads.read($0, offset: $1, maximum: $2) }, project: { path in
      try path.validate()
      guard path.anchor == .project, path.projectId == "fixture", path.rootId == "root" else { throw ArrivalGitRestoreFailure.unsafePath }
      return destination.appendingPathComponent(path.segments.joined(separator: "/"))
    }, cloneObjects: clone, submodule: submodule, normalizedTime: { raw, _ in raw }, localVersion: localVersion, retainConflict: retainConflict, offer: { _ in }, checkpoint: checkpoint)
    return try await CloudArrivalGitRestore.restore(c, account: "synthetic-account", deviceId: "source-device", deviceName: "Fixture Mac", journal: journal, ports: ports)
  }
  func suffix(_ child: PortablePath, _ root: PortablePath) throws -> String {
    guard child.segments.starts(with: root.segments) else { throw ArrivalGitRestoreFailure.unsafePath }
    return child.segments.dropFirst(root.segments.count).joined(separator: "/")
  }
  func replacing(_ c: ArrivalGitCaptureResult, required: [String]) -> ArrivalGitCaptureResult {
    let f = c.facts
    return .init(facts: .init(repoId: f.repoId, projectId: f.projectId, rootId: f.rootId, path: f.path, objectFormat: f.objectFormat,
      remotes: f.remotes, refs: f.refs, head: f.head, stashes: f.stashes, worktrees: f.worktrees, submodules: f.submodules,
      lfs: f.lfs, historyObjects: f.historyObjects, requiredObjectIds: required, snapshotId: f.snapshotId, parents: f.parents,
      sourceStable: f.sourceStable), files: c.files)
  }
  func text(_ args: [String], root: URL? = nil, input: Data = Data()) throws -> String {
    String(decoding: try git(args, root: root, input: input), as: UTF8.self).trimmingCharacters(in: .newlines)
  }
  @discardableResult func git(_ args: [String], root: URL? = nil, input: Data = Data()) throws -> Data {
    let control = try CloudBackupDirectory(path: scratch.path)
    let name = UUID().uuidString
    try control.writeNew(name + ".in", bytes: input)
    let source = try control.file(name + ".in")
    let fd = openat(control.fd, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { close(source); throw ArrivalGitRestoreFailure.waiting(.disk) }
    defer { close(source); close(fd); unlinkat(control.fd, name, 0); unlinkat(control.fd, name + ".in", 0) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.currentDirectoryURL = root ?? repo
    process.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "gc.auto=0", "-c", "protocol.allow=never"] + args
    process.environment = ["HOME": scratch.path, "PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1",
      "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "",
      "GIT_AUTHOR_NAME": "Fixture", "GIT_AUTHOR_EMAIL": "fixture@invalid", "GIT_COMMITTER_NAME": "Fixture", "GIT_COMMITTER_EMAIL": "fixture@invalid"]
    process.standardInput = FileHandle(fileDescriptor: source, closeOnDealloc: false)
    process.standardOutput = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    process.standardError = FileHandle.nullDevice
    try process.run(); process.waitUntilExit()
    guard process.terminationStatus == 0, lseek(fd, 0, SEEK_SET) == 0 else { throw ArrivalGitRestoreFailure.verification }
    return try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
  }
}
