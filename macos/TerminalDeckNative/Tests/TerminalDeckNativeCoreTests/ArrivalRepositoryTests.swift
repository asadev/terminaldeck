import XCTest
import Foundation
import CryptoKit
import Darwin
@testable import TerminalDeckNativeCore

final class ArrivalRepositoryTests: XCTestCase, @unchecked Sendable {
  func test557Branches13WorktreesStashesDetachedIndexAndFilesWithoutSourceMutation() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let root = fixture.repo
    try fixture.write("tracked.txt", "base\n")
    try fixture.write("delete.txt", "delete\n")
    try fixture.write("staged-delete.txt", "delete staged\n")
    try fixture.write("executable", "#!/bin/sh\nexit 0\n")
    try fixture.git(["add", "."])
    try fixture.git(["update-index", "--chmod=+x", "executable"])
    try fixture.git(["commit", "-qm", "base"])
    let base = try fixture.string(["rev-parse", "HEAD"])
    var stashIds: [String] = []
    for n in 1...3 {
      try fixture.write("tracked.txt", "stash \(n)\n")
      try fixture.write("stash-untracked-\(n)", "saved \(n)\n")
      try fixture.git(["stash", "push", "-u", "-qm", "stash-\(n)"])
      stashIds.append(try fixture.string(["rev-parse", "refs/stash"]))
    }
    let refs = (1...556).map { "create refs/heads/fixture-\($0) \(base)\n" }.joined()
    try fixture.git(["update-ref", "--stdin"], input: Data(refs.utf8))
    try fixture.git(["tag", "-a", "fixture-tag", "-m", "tag"])
    let tree = try fixture.string(["rev-parse", "HEAD^{tree}"])
    let detached = try fixture.string(["commit-tree", tree, "-p", base], input: Data("detached only\n".utf8))
    for n in 1...12 {
      try fixture.git(["worktree", "add", "--quiet", "--detach", fixture.folder.appendingPathComponent("tree-\(n)").path, n == 12 ? detached : base])
    }
    try fixture.git(["-C", fixture.folder.appendingPathComponent("tree-12").path, "update-ref", "refs/worktree/fixture-local", detached])
    try fixture.git(["rm", "--quiet", "staged-delete.txt"])
    try fixture.git(["remote", "add", "origin", "https://fixture-user:fixture-password@example.invalid/org/repository.git?token=fixture-token&branch=main"])
    try fixture.git(["remote", "add", "ssh", "git@example.invalid:group/repository.git"])
    try fixture.write("tracked.txt", "staged\n")
    try fixture.git(["add", "tracked.txt"])
    try fixture.write("tracked.txt", "unstaged\n")
    try fixture.write("new file é.txt", "untracked\n")
    try FileManager.default.removeItem(at: root.appendingPathComponent("delete.txt"))
    let indexOnly = try fixture.string(["hash-object", "-w", "--stdin"], input: Data("only in index\n".utf8))
    try fixture.git(["update-index", "--add", "--cacheinfo", "100644,\(indexOnly),index-only.txt"])
    let conflictIds = try ["base", "ours", "theirs"].map { try fixture.string(["hash-object", "-w", "--stdin"], input: Data($0.utf8)) }
    try fixture.write("conflict.txt", "conflict working copy\n")
    let conflict = conflictIds.enumerated().map { "100644 \($0.element) \($0.offset + 1)\tconflict.txt\n" }.joined()
    try fixture.git(["update-index", "--index-info"], input: Data(conflict.utf8))
    try fixture.git(["update-index", "--assume-unchanged", "executable"])
    let beforeRefs = try fixture.git(["show-ref"])
    let beforeIndex = try Data(contentsOf: root.appendingPathComponent(".git/index"))
    let beforeStatus = try fixture.git(["status", "--porcelain=v2", "-z"])
    let secrets = SecretSink()
    let ports = fixture.ports(secrets: secrets)
    let discoveries = try await CloudArrivalRepository.discover(roots: [fixture.folder, root], ports: ports)
    XCTAssertEqual(discoveries.count, 1)
    let discovery = try XCTUnwrap(discoveries.first)
    XCTAssertEqual(discovery.worktrees.count, 13)
    let facts = try await CloudArrivalRepository.captureFacts(discovery, projectId: "fixture", rootId: "root", snapshotId: "s1", ports: ports)
    XCTAssertTrue(facts.sourceStable)
    XCTAssertEqual(facts.refs.filter { $0.name.hasPrefix("refs/heads/") }.count, 557)
    XCTAssertEqual(facts.worktrees.count, 13)
    XCTAssertEqual(facts.stashes.map(\.oid), Array(stashIds.reversed()))
    XCTAssertEqual(facts.stashes.map(\.ordinal), [0, 1, 2])
    XCTAssertTrue(facts.stashes.allSatisfy { $0.untrackedOid != nil && $0.at == 1_795_651_200_000 })
    XCTAssertTrue(facts.refs.contains { $0.name == "refs/tags/fixture-tag" })
    XCTAssertTrue(facts.worktrees.contains { $0.localRefs.contains { $0.name == "refs/worktree/fixture-local" && $0.oid == detached } })
    XCTAssertTrue(facts.requiredObjectIds.contains(detached))
    XCTAssertTrue(facts.requiredObjectIds.contains(indexOnly))
    XCTAssertTrue(conflictIds.allSatisfy(facts.requiredObjectIds.contains))
    let main = try XCTUnwrap(facts.worktrees.first { $0.path.segments.last == "repo" })
    XCTAssertEqual(main.indexEntries.filter { $0.path == "conflict.txt" }.map(\.stage), [1, 2, 3])
    let executable = try XCTUnwrap(main.indexEntries.first { $0.path == "executable" })
    XCTAssertEqual(executable.mode, "100755")
    XCTAssertNotEqual(executable.flags & 0x8000, 0)
    XCTAssertTrue(main.deletedPaths.contains { $0.segments.last == "delete.txt" })
    XCTAssertTrue(main.deletedPaths.contains { $0.segments.last == "staged-delete.txt" })
    XCTAssertTrue(main.deletedPaths.contains { $0.segments.last == "index-only.txt" })
    let changed = try XCTUnwrap(main.files.first { $0.path.segments.last == "tracked.txt" })
    XCTAssertTrue(changed.staged && changed.unstaged && changed.tracked)
    XCTAssertTrue(main.files.contains { $0.path.segments.last == "new file é.txt" && !$0.tracked })
    XCTAssertEqual(facts.remotes.first { $0.name == "origin" }?.url, "https://example.invalid/org/repository.git?branch=main")
    XCTAssertEqual(facts.remotes.first { $0.name == "ssh" }?.url, "git@example.invalid:group/repository.git")
    XCTAssertTrue(facts.remotes.allSatisfy { !$0.reachableAtCapture })
    let secretCount = await secrets.count()
    XCTAssertEqual(secretCount, 1)
    let encoded = try JSONEncoder().encode(facts)
    XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(fixture.folder.path))
    XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("fixture-password"))
    XCTAssertEqual(try JSONDecoder().decode(CloudArrivalRepositoryFacts.self, from: encoded), facts)
    XCTAssertEqual(try fixture.git(["show-ref"]), beforeRefs)
    XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(".git/index")), beforeIndex)
    XCTAssertEqual(try fixture.git(["status", "--porcelain=v2", "-z"]), beforeStatus)
  }

  func testUnstableSourceCaptureIsRetriedAndNeverPublishedPartial() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    try fixture.commitFile()
    let files = ChangingFiles(underlying: ArrivalRepositoryNativeFiles(), changingReads: 1)
    let ports = fixture.ports(files: files)
    let discoveries = try await CloudArrivalRepository.discover(roots: [fixture.repo], ports: ports)
    let discovery = try XCTUnwrap(discoveries.first)
    let facts = try await CloudArrivalRepository.captureFacts(discovery, projectId: "fixture", rootId: "root", snapshotId: "s", ports: ports)
    XCTAssertTrue(facts.sourceStable)
    let readCount = await files.reads()
    XCTAssertGreaterThanOrEqual(readCount, 3)
  }

  func testContinuouslyChangingSourceFailsRatherThanClaimingStable() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    try fixture.commitFile()
    let files = ChangingFiles(underlying: ArrivalRepositoryNativeFiles(), changingReads: Int.max)
    let ports = fixture.ports(files: files)
    let discoveries = try await CloudArrivalRepository.discover(roots: [fixture.repo], ports: ports)
    let discovery = try XCTUnwrap(discoveries.first)
    do {
      _ = try await CloudArrivalRepository.captureFacts(discovery, projectId: "fixture", rootId: "root", snapshotId: "s", maximumAttempts: 2, ports: ports)
      XCTFail("A changing source was called stable")
    } catch { XCTAssertEqual(error as? ArrivalRepositoryFailure, .changingSource) }
  }

  func testURLPathSCPAndNonsecretQueryAreRetained() throws {
    let https = try CloudArrivalRepository.sanitizeRemote("https://fixture:password@example.invalid:8443/a%20space/repo.git?access_token=token&ref=main")
    XCTAssertEqual(https.url, "https://example.invalid:8443/a%20space/repo.git?ref=main")
    XCTAssertNotNil(https.secret)
    XCTAssertEqual(try CloudArrivalRepository.sanitizeRemote("git@example.invalid:group/repo.git").url, "git@example.invalid:group/repo.git")
    XCTAssertEqual(try CloudArrivalRepository.sanitizeRemote("ssh://git@example.invalid:2222/group/repo.git").url, "ssh://git@example.invalid:2222/group/repo.git")
    XCTAssertEqual(try CloudArrivalRepository.sanitizeRemote("../local repo.git"), .init(url: "../local repo.git", secret: nil))
    XCTAssertThrowsError(try CloudArrivalRepository.sanitizeRemote("https://example.invalid/a\n"))
  }

  func testLFSSubmoduleAndIndexFlagsHaveExplicitIdentities() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    try fixture.commitFile()
    let foreign = try Fixture(); defer { foreign.remove() }
    try foreign.write("tracked.txt", "foreign submodule\n")
    try foreign.git(["add", "."]); try foreign.git(["commit", "-qm", "foreign submodule"])
    let commit = try foreign.string(["rev-parse", "HEAD"])
    XCTAssertThrowsError(try fixture.git(["cat-file", "-e", commit]))
    let localBytes = Data("historical LFS payload".utf8)
    let localOid = SHA256.hash(data: localBytes).map { String(format: "%02x", $0) }.joined()
    let localDirectory = fixture.repo.appendingPathComponent(".git/lfs/objects/" + String(localOid.prefix(2)))
    try FileManager.default.createDirectory(at: localDirectory, withIntermediateDirectories: true)
    try localBytes.write(to: localDirectory.appendingPathComponent(localOid))
    let lfs = String(repeating: "a", count: 64)
    try fixture.write("large.dat", "version https://git-lfs.github.com/spec/v1\noid sha256:\(lfs)\nsize 110100487\n")
    try fixture.write("intent.txt", "intent only\n")
    try fixture.git(["add", "large.dat"])
    try fixture.git(["add", "-N", "intent.txt"])
    try fixture.git(["update-index", "--skip-worktree", "tracked.txt"])
    try FileManager.default.removeItem(at: fixture.repo.appendingPathComponent("tracked.txt"))
    try fixture.git(["-c", "protocol.file.allow=always", "submodule", "add", foreign.repo.path, "module"])
    try fixture.git(["update-index", "--add", "--cacheinfo", "160000,\(commit),module"])
    let ports = fixture.ports()
    let discoveries = try await CloudArrivalRepository.discover(roots: [fixture.repo], ports: ports)
    let discovery = try XCTUnwrap(discoveries.first)
    let facts = try await CloudArrivalRepository.captureFacts(discovery, projectId: "fixture", rootId: "root", snapshotId: "s", ports: ports)
    XCTAssertFalse(facts.worktrees.flatMap(\.deletedPaths).contains { $0.segments.last == "tracked.txt" })
    XCTAssertEqual(Set(facts.lfs.map(\.oid)), Set([lfs, localOid]))
    XCTAssertEqual(facts.lfs.first { $0.oid == lfs }?.size, 110100487)
    XCTAssertFalse(facts.requiredObjectIds.contains(commit))
    XCTAssertEqual(facts.submodules.first?.oid, commit)
    XCTAssertEqual(facts.submodules.first?.path.segments.last, "module")
    let entries = try XCTUnwrap(facts.worktrees.first).indexEntries
    XCTAssertNotEqual(try XCTUnwrap(entries.first { $0.path == "tracked.txt" }).flags & 0x40000000, 0)
    XCTAssertNotEqual(try XCTUnwrap(entries.first { $0.path == "intent.txt" }).flags & 0x20000000, 0)
  }

  func testSymlinkIsInertAndEscapingParentIsNeverRead() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let link = fixture.repo.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "../outside")
    let fact = try await ArrivalRepositoryNativeFiles().fact(at: link)
    XCTAssertEqual(fact?.symlinkTarget, "../outside")
    do {
      _ = try await ArrivalRepositoryNativeFiles().fact(at: link.appendingPathComponent("file"))
      XCTFail("Followed an escaping parent")
    } catch { XCTAssertEqual(error as? ArrivalRepositoryFailure, .unsafePath) }
  }

  func testNativeGitPortRejectsMutationAndLFSSymlinkParent() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    do {
      _ = try await ArrivalRepositoryNativeGit(scratch: fixture.scratch).run(at: fixture.repo, arguments: ["config", "user.name", "unwanted"])
      XCTFail("Allowed a source mutation")
    } catch { XCTAssertEqual(error as? ArrivalRepositoryFailure, .unsafePath) }
    let outside = fixture.folder.appendingPathComponent("outside-lfs")
    try FileManager.default.createDirectory(at: outside.appendingPathComponent("objects"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: fixture.repo.appendingPathComponent(".git/lfs"), withDestinationURL: outside)
    do {
      _ = try await ArrivalRepositoryNativeFiles().lfsObjects(in: fixture.repo.appendingPathComponent(".git"))
      XCTFail("Followed an LFS symlink parent")
    } catch { XCTAssertEqual(error as? CloudBackupError, .unsafePath) }
  }

  func testCredentialReferenceRetainsExactURLPunctuationAndDuplicateQueryValues() throws {
    let raw = "https://fixture%26name:p%3Dass@example.invalid/group/repository.git?token=first%26second&token=third%3Dvalue&branch=main#fragment"
    let result = try CloudArrivalRepository.sanitizeRemote(raw)
    XCTAssertEqual(result.url, "https://example.invalid/group/repository.git?branch=main")
    XCTAssertEqual(result.secret, raw)
    let file = CloudArrivalRepositoryFacts.WorkingFile(recordId: "file", path: try PortablePath(anchor: .home, segments: ["fixture"]),
      sha256: String(repeating: "a", count: 64), bytes: Int64.max, mode: 0o100644, modifiedNanoseconds: Int64.max,
      symlinkTarget: nil, tracked: true, staged: false, unstaged: false)
    let fileBytes = try JSONEncoder().encode(file)
    let fileValue = try CloudArrivalWire.decode(CloudValue.self, from: fileBytes)
    XCTAssertEqual(fileValue.raw["bytes"].string, "9223372036854775807")
    XCTAssertEqual(fileValue.raw["modifiedNanoseconds"].string, "9223372036854775807")
    XCTAssertEqual(try JSONDecoder().decode(CloudArrivalRepositoryFacts.WorkingFile.self, from: fileBytes), file)
    let lfs = CloudArrivalRepositoryFacts.LFS(oid: String(repeating: "b", count: 64), size: Int64.max, recordId: "lfs")
    let lfsBytes = try JSONEncoder().encode(lfs)
    let lfsValue = try CloudArrivalWire.decode(CloudValue.self, from: lfsBytes)
    XCTAssertEqual(lfsValue.raw["size"].string, "9223372036854775807")
    XCTAssertEqual(try JSONDecoder().decode(CloudArrivalRepositoryFacts.LFS.self, from: lfsBytes), lfs)
  }

  func testRawCaptureNeverRunsSourceFiltersAndPreservesRenamesInBothObjectFormats() async throws {
    for format in ["sha1", "sha256"] {
      let fixture = try Fixture(objectFormat: format); defer { fixture.remove() }
      try fixture.write("tracked.txt", "base\n")
      try fixture.write(".gitattributes", "* filter=probe\n")
      try fixture.git(["add", "."]); try fixture.git(["commit", "-qm", "base"])
      try fixture.git(["mv", "tracked.txt", "renamed.txt"])
      try fixture.write("renamed.txt", "raw working change\n")
      let marker = fixture.folder.appendingPathComponent("source-filter-ran")
      let quotedMarker = "'" + marker.path.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
      try fixture.git(["config", "filter.probe.clean", "/usr/bin/tee " + quotedMarker])
      let indexBefore = try Data(contentsOf: fixture.repo.appendingPathComponent(".git/index"))
      let configBefore = try Data(contentsOf: fixture.repo.appendingPathComponent(".git/config"))
      let ports = fixture.ports()
      let discoveries = try await CloudArrivalRepository.discover(roots: [fixture.repo], ports: ports)
      let discovery = try XCTUnwrap(discoveries.first)
      let facts = try await CloudArrivalRepository.captureFacts(discovery, projectId: "fixture", rootId: "root", snapshotId: "raw", ports: ports)
      XCTAssertEqual(facts.objectFormat, format)
      XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
      let tree = try XCTUnwrap(facts.worktrees.first)
      XCTAssertTrue(tree.deletedPaths.contains { $0.segments.last == "tracked.txt" })
      XCTAssertTrue(tree.files.contains { $0.path.segments.last == "renamed.txt" && $0.staged && $0.unstaged })
      XCTAssertTrue(tree.files.contains { $0.path.segments.last == ".gitattributes" && !$0.staged && !$0.unstaged })
      XCTAssertEqual(try Data(contentsOf: fixture.repo.appendingPathComponent(".git/index")), indexBefore)
      XCTAssertEqual(try Data(contentsOf: fixture.repo.appendingPathComponent(".git/config")), configBefore)
    }
  }

  func testCanonicalLFSRootRejectsSymlinkParentAfterSuccessfulRootRead() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let common = fixture.repo.appendingPathComponent(".git")
    let files = ArrivalRepositoryNativeFiles()
    let initial = try await files.lfsObjects(in: common)
    XCTAssertTrue(initial.isEmpty)
    let outside = fixture.folder.appendingPathComponent("outside-lfs")
    try FileManager.default.createDirectory(at: outside.appendingPathComponent("objects"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: common.appendingPathComponent("lfs"), withDestinationURL: outside)
    do {
      _ = try await files.lfsObjects(in: common)
      XCTFail("Followed an LFS symlink parent")
    } catch { XCTAssertEqual(error as? CloudBackupError, .unsafePath) }
  }

  func testBareAndUnbornRepositoriesAreDiscovered() async throws {
    let fixture = try Fixture(); defer { fixture.remove() }
    let ports = fixture.ports()
    let unbornDiscoveries = try await CloudArrivalRepository.discover(roots: [fixture.repo], ports: ports)
    let unborn = try XCTUnwrap(unbornDiscoveries.first)
    let facts = try await CloudArrivalRepository.captureFacts(unborn, projectId: "fixture", rootId: "root", snapshotId: "s", ports: ports)
    XCTAssertNil(facts.head.oid)
    XCTAssertEqual(facts.head.ref, "refs/heads/main")
    let bare = fixture.folder.appendingPathComponent("bare.git")
    try fixture.git(["init", "--bare", "--quiet", "--template=" + fixture.template.path, bare.path])
    let bareDiscoveries = try await CloudArrivalRepository.discover(roots: [bare], ports: ports)
    let discovery = try XCTUnwrap(bareDiscoveries.first)
    let bareFacts = try await CloudArrivalRepository.captureFacts(discovery, projectId: "fixture", rootId: "root", snapshotId: "bare", ports: ports)
    XCTAssertTrue(bareFacts.sourceStable)
    XCTAssertTrue(bareFacts.worktrees.isEmpty)
  }
}

private actor SecretSink {
  private var calls = 0
  func store(_ value: String) -> String { calls += 1; return "sealed-credential" }
  func count() -> Int { calls }
}

private actor ChangingFiles: ArrivalRepositoryFilePort {
  let underlying: ArrivalRepositoryNativeFiles
  let changingReads: Int
  private var count = 0
  init(underlying: ArrivalRepositoryNativeFiles, changingReads: Int) { self.underlying = underlying; self.changingReads = changingReads }
  func repositoryCandidates(in root: URL) async throws -> [URL] { try await underlying.repositoryCandidates(in: root) }
  func lfsObjects(in commonGitDirectory: URL) async throws -> [CloudArrivalRepositoryFacts.LFS] {
    try await underlying.lfsObjects(in: commonGitDirectory)
  }
  func fact(at path: URL) async throws -> ArrivalRepositoryFileFact? {
    guard let fact = try await underlying.fact(at: path) else { return nil }
    if path.lastPathComponent != "tracked.txt" { return fact }
    count += 1
    return .init(sha256: count <= changingReads ? String(repeating: String(count % 10), count: 64) : fact.sha256,
                 blobSHA1: fact.blobSHA1, blobSHA256: fact.blobSHA256, bytes: fact.bytes, mode: fact.mode, modifiedNanoseconds: fact.modifiedNanoseconds)
  }
  func reads() -> Int { count }
}

private final class Fixture: @unchecked Sendable {
  let folder: URL
  let repo: URL
  let scratch: URL
  let template: URL
  init(objectFormat: String = "sha1") throws {
    // NSURL retains macOS's /var alias even after resolvingSymlinksInPath; Git uses POSIX realpath.
    guard let canonical = realpath(FileManager.default.temporaryDirectory.path, nil) else { throw ArrivalRepositoryFailure.unavailable }
    defer { free(canonical) }
    folder = URL(fileURLWithPath: String(cString: canonical)).appendingPathComponent("arrival-repository-tests-" + UUID().uuidString)
    repo = folder.appendingPathComponent("repo")
    scratch = folder.appendingPathComponent("control")
    template = folder.appendingPathComponent("empty-template")
    for directory in [folder, repo, scratch, template] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
    try git(["init", "--quiet", "--initial-branch=main", "--object-format=" + objectFormat, "--template=" + template.path])
  }
  func remove() { try? FileManager.default.removeItem(at: folder) }
  func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: repo.appendingPathComponent(path)) }
  func commitFile() throws { try write("tracked.txt", "base\n"); try git(["add", "."]); try git(["commit", "-qm", "base"]) }
  @discardableResult func git(_ arguments: [String], input: Data = Data()) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.currentDirectoryURL = repo
    process.arguments = ["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "-c", "core.hooksPath=/dev/null",
                         "-c", "core.fsmonitor=false", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false"] + arguments
    process.environment = ["HOME": scratch.path, "PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1",
                           "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0",
                           "GIT_AUTHOR_DATE": "2026-11-26T00:00:00Z", "GIT_COMMITTER_DATE": "2026-11-26T00:00:00Z"]
    let inputFile = scratch.appendingPathComponent(UUID().uuidString)
    let outputFile = scratch.appendingPathComponent(UUID().uuidString)
    try input.write(to: inputFile); try Data().write(to: outputFile)
    defer { try? FileManager.default.removeItem(at: inputFile); try? FileManager.default.removeItem(at: outputFile) }
    let stdin = try FileHandle(forReadingFrom: inputFile), stdout = try FileHandle(forWritingTo: outputFile)
    defer { try? stdin.close(); try? stdout.close() }
    process.standardInput = stdin; process.standardOutput = stdout; process.standardError = FileHandle.nullDevice
    try process.run(); process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw ArrivalRepositoryFailure.unavailable }
    return try Data(contentsOf: outputFile)
  }
  func string(_ arguments: [String], input: Data = Data()) throws -> String {
    String(decoding: try git(arguments, input: input), as: UTF8.self).trimmingCharacters(in: .newlines)
  }
  func ports(files: any ArrivalRepositoryFilePort = ArrivalRepositoryNativeFiles(), secrets: SecretSink = SecretSink()) -> ArrivalRepositoryPorts {
    let base = folder
    return .init(git: ArrivalRepositoryNativeGit(scratch: scratch), files: files, exportPath: { url in
      guard url.path == base.path || url.path.hasPrefix(base.path + "/") else { throw ArrivalRepositoryFailure.unsafePath }
      return try PortablePath(anchor: .project, projectId: "fixture", rootId: "root", segments: url.path == base.path ? [] : url.path.dropFirst(base.path.count + 1).split(separator: "/").map(String.init))
    }, identity: { url in
      let relative = url.path.replacingOccurrences(of: base.path, with: "fixture")
      return SHA256.hash(data: Data(relative.utf8)).map { String(format: "%02x", $0) }.joined()
    }, credentialRef: { await secrets.store($0) })
  }
}
