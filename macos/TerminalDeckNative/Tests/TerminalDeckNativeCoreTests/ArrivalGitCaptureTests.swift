import XCTest
import Foundation
import CryptoKit
import Darwin
@testable import TerminalDeckNativeCore

final class ArrivalGitCaptureTests: XCTestCase, @unchecked Sendable {
  func test104MiBBlobAndOver512MiBHistoryStreamWithoutWholeObjectBuffer() async throws {
    let f = try CaptureFixture()
    defer { f.remove() }
    // Incompressible committed bytes make the actual pack exceed the former total ceiling.
    // Delete only the scratch working files afterwards, so this checks history rather than five file copies.
    for n in 0..<5 {
      try f.randomFile("large-\(n).bin", bytes: 104 * 1024 * 1024, seed: UInt64(n + 1))
    }
    try f.git(["add", "."])
    try f.git(["commit", "-qm", "large synthetic history"])
    let oid = try f.text(["rev-parse", "HEAD:large-0.bin"])
    XCTAssertEqual(try f.text(["cat-file", "-s", oid]), String(104 * 1024 * 1024))
    for n in 0..<5 { try FileManager.default.removeItem(at: f.repo.appendingPathComponent("large-\(n).bin")) }
    let before = try f.sourceStamp()
    let result = try await f.capture()
    let history = try XCTUnwrap(result.files.first { $0.role == .history && $0.full })
    XCTAssertGreaterThan(history.bytes.value, 512 * 1024 * 1024)
    XCTAssertEqual(history.storageClass, .secrets)
    XCTAssertGreaterThan(history.slices.count, 8)
    let stats = await f.sealer.stats()
    XCTAssertEqual(stats.maxRead, CloudArrivalBundle.readBufferBytes)
    XCTAssertEqual(stats.bytes, history.bytes.value)
    XCTAssertEqual(try f.sourceStamp(), before)
    let pack = try await f.sealer.path(for: history.entryId)
    let restored = try f.emptyRestore()
    try f.git(["-C", restored.path, "index-pack", "--strict", "--stdin"], inputFile: pack)
    XCTAssertEqual(try f.text(["-C", restored.path, "cat-file", "-s", oid]), String(104 * 1024 * 1024))
    XCTAssertTrue(result.facts.sourceStable)
    try await f.assertNoPush()
  }

  func testMoreThan20000ReachableObjectsHaveNoLegacyObjectCountCeiling() async throws {
    let f = try CaptureFixture()
    defer { f.remove() }
    var input = Data()
    for n in 1...20_001 {
      let value = "synthetic-\(n)\n"
      input.append(Data("blob\nmark :\(n)\ndata \(value.utf8.count)\n\(value)\n".utf8))
    }
    input.append(Data("commit refs/heads/main\ncommitter Fixture <fixture@invalid> 1795651200 +0000\ndata 7\nfixture\n".utf8))
    for n in 1...20_001 { input.append(Data("M 100644 :\(n) file-\(n)\n".utf8)) }
    input.append(Data("\ndone\n".utf8))
    try f.git(["fast-import", "--quiet"], input: input)
    let result = try await f.capture()
    let full = try XCTUnwrap(result.files.first { $0.role == .history && $0.full })
    let restored = try f.emptyRestore()
    let pack = try await f.sealer.path(for: full.entryId)
    try f.git(["-C", restored.path, "index-pack", "--strict", "--stdin"], inputFile: pack)
    let head = try XCTUnwrap(result.facts.head.oid)
    let objects = try f.text(["-C", restored.path, "rev-list", "--objects", "--no-object-names", head])
    XCTAssertGreaterThan(objects.split(separator: "\n").count, 20_000)
  }

  func testAllStashesDetachedHeadsConflictAndIndexOnlyObjectsAreKept() async throws {
    let f = try CaptureFixture()
    defer { f.remove() }
    try f.commit()
    var stashes: [String] = []
    for n in 0..<3 {
      try f.write("tracked.txt", "stash \(n)\n")
      try f.write("untracked-\(n)", "stash untracked \(n)\n")
      try f.git(["stash", "push", "-u", "-qm", "stash \(n)"])
      stashes.append(try f.text(["rev-parse", "refs/stash"]))
    }
    let indexOnly = try f.text(["hash-object", "-w", "--stdin"], input: Data("index only bytes\n".utf8))
    try f.git(["update-index", "--add", "--cacheinfo", "100644,\(indexOnly),index-only.txt"])
    let conflict = try ["base", "ours", "theirs"].map { try f.text(["hash-object", "-w", "--stdin"], input: Data($0.utf8)) }
    let entries = conflict.enumerated().map { "100644 \($0.element) \($0.offset + 1)\tconflicted.txt\n" }.joined()
    try f.git(["update-index", "--index-info"], input: Data(entries.utf8))
    let tree = try f.text(["rev-parse", "HEAD^{tree}"])
    let detached = try f.text(["commit-tree", tree], input: Data("detached only\n".utf8))
    let linked = f.folder.appendingPathComponent("linked")
    try f.git(["worktree", "add", "--quiet", "--detach", linked.path, detached])
    let linkedIndex = URL(fileURLWithPath: try f.text(["-C", linked.path, "rev-parse", "--path-format=absolute", "--git-path", "index"]))
    let before = try f.sourceStamp(extraIndex: linkedIndex)
    let result = try await f.capture()
    XCTAssertEqual(Set(result.facts.stashes.map(\.oid)), Set(stashes))
    XCTAssertTrue(result.facts.requiredObjectIds.contains(indexOnly))
    XCTAssertTrue(conflict.allSatisfy(result.facts.requiredObjectIds.contains))
    XCTAssertTrue(result.facts.requiredObjectIds.contains(detached))
    XCTAssertEqual(result.facts.worktrees.count, 2)
    let history = try XCTUnwrap(result.files.first { $0.role == .history && $0.full })
    let pack = try await f.sealer.path(for: history.entryId)
    let restored = try f.emptyRestore()
    try f.git(["-C", restored.path, "index-pack", "--strict", "--stdin"], inputFile: pack)
    for id in stashes + conflict + [indexOnly, detached] {
      XCTAssertEqual(try f.text(["-C", restored.path, "cat-file", "-t", id]), conflict.contains(id) || id == indexOnly ? "blob" : "commit")
    }
    XCTAssertEqual(try f.sourceStamp(extraIndex: linkedIndex), before)
    try await f.assertNoPush()
  }

  func testReachableLocalPCRemoteStillGetsSelfContainedFullFallback() async throws {
    let f = try CaptureFixture(reachable: true)
    defer { f.remove() }
    try f.commit()
    let head = try f.text(["rev-parse", "HEAD"])
    try f.git(["remote", "add", "pc", "git@fixture-desk:work/repository.git"])
    let result = try await f.capture(base: .init(remoteName: "pc", prerequisites: [head]))
    let histories = result.files.filter { $0.role == .history }
    XCTAssertEqual(histories.count, 1)
    XCTAssertTrue(histories.allSatisfy { $0.full && $0.prerequisites.isEmpty })
    let restored = try f.emptyRestore()
    let pack = try await f.sealer.path(for: try XCTUnwrap(histories.first).entryId)
    try f.git(["-C", restored.path, "index-pack", "--strict", "--stdin"], inputFile: pack)
    XCTAssertEqual(try f.text(["-C", restored.path, "cat-file", "-t", head]), "commit")
  }

  func testLocalDiskAndUnavailableRemoteNeverBecomePrerequisites() async throws {
    let f = try CaptureFixture()
    defer { f.remove() }
    try f.commit()
    let head = try f.text(["rev-parse", "HEAD"])
    try f.git(["remote", "add", "origin", "https://example.invalid/org/repository.git"])
    try f.git(["remote", "add", "disk", f.folder.appendingPathComponent("missing.git").path])
    let result = try await f.capture(base: .init(remoteName: "origin", prerequisites: [head]))
    XCTAssertEqual(result.files.filter { $0.role == .history }.count, 1)
    XCTAssertTrue(result.facts.historyObjects.allSatisfy { $0.full && $0.prerequisites.isEmpty })
    XCTAssertFalse(result.facts.remotes.contains { $0.reachableAtCapture })
  }

  func testDurableReachableRemoteGetsExactIncrementAndFullSealedFallback() async throws {
    let f = try CaptureFixture(reachable: true)
    defer { f.remove() }
    try f.commit()
    let base = try f.text(["rev-parse", "HEAD"])
    try f.write("tracked.txt", "new commit\n")
    try f.git(["commit", "-qam", "second"])
    let head = try f.text(["rev-parse", "HEAD"])
    try f.git(["remote", "add", "origin", "https://example.invalid/org/repository.git"])
    let result = try await f.capture(base: .init(remoteName: "origin", prerequisites: [base, base]))
    let increment = try XCTUnwrap(result.files.first { $0.role == .history && !$0.full })
    XCTAssertEqual(increment.prerequisites, [base])
    let full = try XCTUnwrap(result.files.first { $0.role == .history && $0.full })
    XCTAssertTrue(full.prerequisites.isEmpty)
    let restored = try f.emptyRestore()
    let pack = try await f.sealer.path(for: full.entryId)
    try f.git(["-C", restored.path, "index-pack", "--strict", "--stdin"], inputFile: pack)
    for id in [base, head] { XCTAssertEqual(try f.text(["-C", restored.path, "cat-file", "-t", id]), "commit") }
    XCTAssertEqual(result.facts.historyObjects.filter { !$0.full }.map(\.prerequisites), increment.slices.map { _ in [base] })
    try await f.assertNoPush()
  }

  func testMissingIncrementalPrerequisiteUsesFullPack() async throws {
    let f = try CaptureFixture(reachable: true)
    defer { f.remove() }
    try f.commit()
    try f.git(["remote", "add", "origin", "https://example.invalid/org/repository.git"])
    let result = try await f.capture(base: .init(remoteName: "origin", prerequisites: [String(repeating: "f", count: 40)]))
    XCTAssertEqual(result.files.filter { $0.role == .history }.count, 1)
    XCTAssertTrue(result.facts.historyObjects.allSatisfy(\.full))
  }

  func testCommittedSecretAndDistinctStagedWorkingBytesDoNotDisappear() async throws {
    let f = try CaptureFixture()
    defer { f.remove() }
    let synthetic = Data("SYNTHETIC_TEST_ONLY=not-a-real-credential\n".utf8)
    try synthetic.write(to: f.repo.appendingPathComponent(".env"))
    try f.commit()
    let committed = try f.text(["rev-parse", "HEAD:.env"])
    try f.write(".env", "synthetic staged value\n")
    try f.git(["add", ".env"])
    let staged = try f.text(["rev-parse", ":.env"])
    try f.write(".env", "synthetic working value\n")
    let before = try f.sourceStamp()
    let result = try await f.capture()
    XCTAssertTrue(result.files.allSatisfy { $0.storageClass == .secrets })
    let full = try XCTUnwrap(result.files.first { $0.role == .history && $0.full })
    let restored = try f.emptyRestore()
    let pack = try await f.sealer.path(for: full.entryId)
    try f.git(["-C", restored.path, "index-pack", "--strict", "--stdin"], inputFile: pack)
    XCTAssertEqual(try f.git(["-C", restored.path, "cat-file", "blob", committed]), synthetic)
    XCTAssertEqual(try f.git(["-C", restored.path, "cat-file", "blob", staged]), Data("synthetic staged value\n".utf8))
    let working = try XCTUnwrap(result.facts.worktrees.flatMap(\.files).first { $0.path.segments.last == ".env" })
    let kept = try await f.sealer.path(for: working.recordId)
    XCTAssertEqual(try Data(contentsOf: kept), Data("synthetic working value\n".utf8))
    XCTAssertEqual(try f.sourceStamp(), before)
  }

  func testHistoricalLFSPayloadIsExplicitlyInventoriedAndStreamed() async throws {
    let f = try CaptureFixture()
    defer { f.remove() }
    let bytes = Data("synthetic-lfs-body\n".utf8)
    let id = CloudArrivalGitCapture.hash(bytes)
    let lfs = f.repo.appendingPathComponent(".git/lfs/objects/" + String(id.prefix(2)) + "/" + String(id.dropFirst(2).prefix(2)))
    try FileManager.default.createDirectory(at: lfs, withIntermediateDirectories: true)
    try bytes.write(to: lfs.appendingPathComponent(id))
    try f.write("asset.bin", "version https://git-lfs.github.com/spec/v1\noid sha256:\(id)\nsize \(bytes.count)\n")
    try f.commit()
    try f.git(["rm", "--quiet", "asset.bin"])
    try f.git(["commit", "-qm", "historical pointer only"])
    let result = try await f.capture()
    XCTAssertTrue(result.facts.lfs.contains { $0.oid == id && $0.size == bytes.count })
    let payload = try XCTUnwrap(result.files.first { $0.role == .lfs && $0.sha256 == id })
    let path = try await f.sealer.path(for: payload.entryId)
    XCTAssertEqual(try Data(contentsOf: path), bytes)
    XCTAssertEqual(payload.storageClass, .secrets)
  }

  func testMissingHistoricalLFSFailsWithoutCallingSnapshotComplete() async throws {
    let f = try CaptureFixture()
    defer { f.remove() }
    try f.write("asset.bin", "version https://git-lfs.github.com/spec/v1\noid sha256:\(String(repeating: "a", count: 64))\nsize 100\n")
    try f.commit()
    try f.git(["rm", "--quiet", "asset.bin"])
    try f.git(["commit", "-qm", "pointer remains in history"])
    do {
      _ = try await f.capture()
      XCTFail("Missing historical LFS payload was called complete")
    } catch { XCTAssertEqual(error as? ArrivalGitCaptureFailure, .missingLFS) }
  }

  func testChangedSourceRetriesOnlyItsSnapshotAndLeavesSourceIntact() async throws {
    let f = try CaptureFixture()
    defer { f.remove() }
    try f.commit()
    let mutator = MutatingPack(base: ArrivalGitCaptureNativeGit(scratch: f.scratch), path: f.repo.appendingPathComponent("tracked.txt"), once: true)
    let result = try await f.capture(git: mutator)
    let calls = await mutator.count()
    XCTAssertEqual(calls, 2)
    XCTAssertTrue(result.facts.sourceStable)
    let file = try XCTUnwrap(result.facts.worktrees.flatMap(\.files).first { $0.path.segments.last == "tracked.txt" })
    XCTAssertEqual(file.sha256, CloudArrivalGitCapture.hash(Data("changed synthetic working file\n".utf8)))
  }

  func testContinuouslyChangingSourceNeverReturnsPublishableFacts() async throws {
    let f = try CaptureFixture()
    defer { f.remove() }
    try f.commit()
    let mutator = MutatingPack(base: ArrivalGitCaptureNativeGit(scratch: f.scratch), path: f.repo.appendingPathComponent("tracked.txt"), once: false)
    do {
      _ = try await f.capture(git: mutator, attempts: 2)
      XCTFail("Changing snapshot was returned")
    } catch { XCTAssertEqual(error as? ArrivalGitCaptureFailure, .changingSource) }
    let calls = await mutator.count()
    XCTAssertEqual(calls, 2)
  }

  func testEscapingWorkingSymlinkIsCapturedAsInertLinkBytes() async throws {
    let f = try CaptureFixture()
    defer { f.remove() }
    try f.commit()
    let target = "../../outside-do-not-read"
    try FileManager.default.createSymbolicLink(atPath: f.repo.appendingPathComponent("link").path, withDestinationPath: target)
    let result = try await f.capture()
    let link = try XCTUnwrap(result.facts.worktrees.flatMap(\.files).first { $0.path.segments.last == "link" })
    XCTAssertEqual(link.symlinkTarget, target)
    let path = try await f.sealer.path(for: link.recordId)
    XCTAssertEqual(try Data(contentsOf: path), Data(target.utf8))
  }

  func testOutputInsideSourceIsRefusedBeforeWriting() async throws {
    let f = try CaptureFixture()
    defer { f.remove() }
    try f.commit()
    do {
      _ = try await f.capture(package: f.repo.appendingPathComponent("must-not-exist"))
      XCTFail("Capture wrote inside source")
    } catch { XCTAssertEqual(error as? CloudBackupError, .unsafePath) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.repo.appendingPathComponent("must-not-exist").path))
  }

  func testShallowBoundaryCannotBeMisreportedAsFullHistory() async throws {
    let f = try CaptureFixture()
    defer { f.remove() }
    try f.commit()
    let head = try f.text(["rev-parse", "HEAD"])
    try Data((head + "\n").utf8).write(to: f.repo.appendingPathComponent(".git/shallow"))
    do {
      _ = try await f.capture()
      XCTFail("Shallow history was called a full recovery pack")
    } catch { XCTAssertEqual(error as? CloudBackupError, .incomplete) }
    let stats = await f.sealer.stats()
    XCTAssertEqual(stats.bytes, 0)
  }

  func testRemoteSanitizerRetainsPathSCPRoutingAndDropsOnlyCredentials() throws {
    XCTAssertEqual(CloudBackupGit.sanitizedRemote("https://fixture:synthetic@example.invalid/org/repo.git?token=fake&branch=main"),
      "https://example.invalid/org/repo.git?branch=main")
    XCTAssertEqual(CloudBackupGit.sanitizedRemote("git@example.invalid:group/repo.git"), "git@example.invalid:group/repo.git")
    XCTAssertEqual(CloudBackupGit.sanitizedRemote("ssh://git@example.invalid/group/repo.git"), "ssh://git@example.invalid/group/repo.git")
  }

  func testProductionSealerRejectsOrdinaryClassAndUsesSecretJournalSender() async throws {
    let f = try CaptureFixture()
    defer { f.remove() }
    let subject = UUID().uuidString.lowercased()
    // Resolve after creation, as the journal's canonical path check requires an existing directory.
    let journalRoot = f.folder.appendingPathComponent("journal")
    try FileManager.default.createDirectory(at: journalRoot, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    let journal = CloudArrivalJournal(directory: journalRoot.resolvingSymlinksInPath())
    let sender = CaptureSender()
    let key = Data(repeating: 7, count: 32)
    let signKey = P256.Signing.PrivateKey()
    let signer: CloudSyncSigner = { data in CloudSecretsCrypto.encode(try signKey.signature(for: data).rawRepresentation) }
    func context(_ storageClass: CloudStorageClass) -> ArrivalBundleContext {
      .init(subject: subject, projectId: "fixture", kind: "code", storageClass: storageClass,
        keyEpoch: 1, createdBy: subject, createdAt: 1_795_651_200_000)
    }
    XCTAssertThrowsError(try ArrivalGitCaptureBundleSealer(context: context(.brain), rootKey: key, signer: signer, journal: journal, sender: sender))
    let sealer = try ArrivalGitCaptureBundleSealer(context: context(.secrets), rootKey: key, signer: signer, journal: journal, sender: sender)
    let bytes = Data("synthetic source\n".utf8)
    let slices = try await sealer.seal(entryId: "fixture-source", versionId: UUID().uuidString.lowercased(), bytes: try .init(Int64(bytes.count))) { offset, maximum in
      bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + maximum))
    }
    XCTAssertEqual(slices.count, 1)
    let descriptors = await sender.descriptors()
    XCTAssertEqual(descriptors.count, 1)
    let descriptor = try XCTUnwrap(descriptors.first)
    XCTAssertEqual(descriptor.storageClass, .secrets)
    XCTAssertEqual(descriptor.kind, "code")
    let part = try XCTUnwrap(descriptor.parts.first)
    let cipher = try await journal.read(bundleId: descriptor.bundleId, part: part)
    XCTAssertEqual(CloudSecretsCrypto.hash(cipher), part.sha256)
  }
}

private actor CaptureSealer {
  let directory: URL
  private var outputs: [String: URL] = [:]
  private var total: Int64 = 0
  private var maximum = 0
  init(directory: URL) { self.directory = directory }
  func seal(id: String, version: String, bytes: ArrivalCounter, read: CloudArrivalBundle.Read) async throws -> [ArrivalSlice] {
    let path = directory.appendingPathComponent(UUID().uuidString)
    let fd = open(path.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ArrivalRepositoryFailure.unavailable }
    defer { close(fd) }
    var offset: Int64 = 0
    var slices: [ArrivalSlice] = []
    while offset < bytes.value {
      let chunk = try await read(offset, CloudArrivalBundle.readBufferBytes)
      guard !chunk.isEmpty else { throw ArrivalGitCaptureFailure.invalidSeal }
      maximum = max(maximum, chunk.count)
      total += Int64(chunk.count)
      try CloudBackupDirectory.writeAll(fd, chunk)
      slices.append(.init(bundleId: UUID().uuidString.lowercased(), partNumber: 1, offset: .zero,
        length: try .init(Int64(chunk.count)), sha256: CloudArrivalGitCapture.hash(chunk)))
      offset += Int64(chunk.count)
    }
    guard fsync(fd) == 0 else { throw ArrivalRepositoryFailure.unavailable }
    outputs[id] = path
    return slices
  }
  func path(for id: String) throws -> URL {
    guard let value = outputs[id] else { throw ArrivalRepositoryFailure.unavailable }
    return value
  }
  func stats() -> (bytes: Int64, maxRead: Int) { (total, maximum) }
}

private actor CaptureSender: ArrivalSenderPort {
  private var sent: [ArrivalDescriptor] = []
  func send(descriptor: ArrivalDescriptor, priority: ArrivalPriority) throws -> ArrivalBundleReceipt {
    guard priority == .code else { throw ArrivalGitCaptureFailure.invalidSeal }
    sent.append(descriptor)
    return .init(bundleId: descriptor.bundleId, descriptorHash: try CloudArrivalWire.descriptorHash(descriptor),
      cipherBytes: descriptor.cipherBytes, partsRoot: try CloudArrivalWire.partsRoot(descriptor), committedAt: 1_795_651_200_000, sequence: try .init(Int64(sent.count)))
  }
  func resume(bundleId: String) throws -> ArrivalBundleReceipt { throw ArrivalRepositoryFailure.unavailable }
  func descriptors() -> [ArrivalDescriptor] { sent }
}

private actor MutatingPack: ArrivalGitCaptureGitPort {
  let base: ArrivalGitCaptureNativeGit
  let path: URL
  let once: Bool
  private var calls = 0
  init(base: ArrivalGitCaptureNativeGit, path: URL, once: Bool) { self.base = base; self.path = path; self.once = once }
  func pack(at root: URL, roots: [String], prerequisites: [String], output: URL) async throws {
    try await base.pack(at: root, roots: roots, prerequisites: prerequisites, output: output)
    calls += 1
    if !once || calls == 1 {
      try Data((once ? "changed synthetic working file\n" : "change \(calls)\n").utf8).write(to: path)
    }
  }
  func lfsPointers(at root: URL, roots: [String]) async throws -> [CloudArrivalRepositoryFacts.LFS] {
    try await base.lfsPointers(at: root, roots: roots)
  }
  func count() -> Int { calls }
}

private actor CaptureGitCalls: ArrivalRepositoryGitPort {
  let base: ArrivalRepositoryNativeGit
  private var calls: [[String]] = []
  init(scratch: URL) { base = .init(scratch: scratch) }
  func run(at root: URL, arguments: [String]) async throws -> ArrivalRepositoryCommandResult {
    calls.append(arguments)
    return try await base.run(at: root, arguments: arguments)
  }
  func commands() -> [[String]] { calls }
}

private final class CaptureFixture: @unchecked Sendable {
  let folder: URL
  let repo: URL
  let scratch: URL
  let template: URL
  let sealed: URL
  let sealer: CaptureSealer
  let calls: CaptureGitCalls
  let reachable: Bool
  init(reachable: Bool = false) throws {
    guard let physical = realpath(FileManager.default.temporaryDirectory.path, nil) else { throw ArrivalRepositoryFailure.unavailable }
    defer { free(physical) }
    folder = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("arrival-git-capture-" + UUID().uuidString)
    repo = folder.appendingPathComponent("repo")
    scratch = folder.appendingPathComponent("control")
    template = folder.appendingPathComponent("template")
    sealed = folder.appendingPathComponent("sink")
    self.reachable = reachable
    sealer = CaptureSealer(directory: sealed)
    calls = CaptureGitCalls(scratch: scratch)
    for path in [repo, scratch, template, sealed] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
    try git(["init", "--quiet", "--initial-branch=main", "--template=" + template.path])
  }
  func remove() { try? FileManager.default.removeItem(at: folder) }
  func write(_ name: String, _ value: String) throws { try Data(value.utf8).write(to: repo.appendingPathComponent(name)) }
  func commit() throws {
    if !FileManager.default.fileExists(atPath: repo.appendingPathComponent("tracked.txt").path) { try write("tracked.txt", "base\n") }
    try git(["add", "."])
    try git(["commit", "-qm", "synthetic fixture"])
  }
  func emptyRestore() throws -> URL {
    let path = folder.appendingPathComponent("restore-" + UUID().uuidString)
    try git(["init", "--quiet", "--bare", "--template=" + template.path, path.path])
    return path
  }
  func sourceStamp(extraIndex: URL? = nil) throws -> [Data] {
    var values = [try git(["show-ref"]), try Data(contentsOf: repo.appendingPathComponent(".git/index")),
      try git(["status", "--porcelain=v2", "-z"]), try Data(contentsOf: repo.appendingPathComponent(".git/config"))]
    values.append(try Data(contentsOf: repo.appendingPathComponent(".git/HEAD")))
    let stashLog = repo.appendingPathComponent(".git/logs/refs/stash")
    if FileManager.default.fileExists(atPath: stashLog.path) { values.append(try Data(contentsOf: stashLog)) }
    if let extraIndex { values.append(try Data(contentsOf: extraIndex)) }
    return values
  }
  func repositoryPorts() -> ArrivalRepositoryPorts {
    let base = folder
    let reachable = reachable
    return .init(git: calls, files: ArrivalRepositoryNativeFiles(), exportPath: { url in
      guard url.path.hasPrefix(base.path + "/") else { throw ArrivalRepositoryFailure.unsafePath }
      return try .init(anchor: .project, projectId: "fixture", rootId: "root", segments: url.path.dropFirst(base.path.count + 1).split(separator: "/").map(String.init))
    }, identity: { url in
      CloudArrivalGitCapture.hash(Data(url.path.dropFirst(base.path.count).utf8))
    }, credentialRef: { _ in "synthetic-sealed-credential-ref" }, remoteReachable: { _, _ in reachable })
  }
  func capture(base: ArrivalGitCaptureBase? = nil, git: (any ArrivalGitCaptureGitPort)? = nil, attempts: Int = 3,
    package: URL? = nil) async throws -> ArrivalGitCaptureResult {
    let repository = repositoryPorts()
    let discovered = try await CloudArrivalRepository.discover(roots: [repo], ports: repository)
    let discovery = try XCTUnwrap(discovered.first)
    let sealer = sealer
    let ports = ArrivalGitCapturePorts(repository: repository, git: git ?? ArrivalGitCaptureNativeGit(scratch: scratch), seal: {
      try await sealer.seal(id: $0, version: $1, bytes: $2, read: $3)
    }, incrementalBase: { _ in base })
    return try await CloudArrivalGitCapture.capture(discovery, projectId: "fixture", rootId: "root", snapshotId: "synthetic-snapshot",
      package: package ?? folder.appendingPathComponent("package-" + UUID().uuidString), maximumAttempts: attempts, ports: ports)
  }
  func assertNoPush(file: StaticString = #filePath, line: UInt = #line) async throws {
    let commands = await calls.commands()
    XCTAssertFalse(commands.contains { $0.contains("push") || $0.contains("fetch") || $0.contains("remote") }, file: file, line: line)
  }
  func randomFile(_ name: String, bytes: Int, seed: UInt64) throws {
    let fd = open(repo.appendingPathComponent(name).path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ArrivalRepositoryFailure.unavailable }
    defer { close(fd) }
    var state = seed
    var words = [UInt64](repeating: 0, count: CloudArrivalBundle.readBufferBytes / 8)
    var remaining = bytes
    while remaining > 0 {
      for i in words.indices { state ^= state << 13; state ^= state >> 7; state ^= state << 17; words[i] = state }
      let chunk = try words.withUnsafeBufferPointer { buffer -> Data in
        guard let start = buffer.baseAddress else { throw ArrivalRepositoryFailure.unavailable }
        return Data(bytes: start, count: min(remaining, buffer.count * 8))
      }
      try CloudBackupDirectory.writeAll(fd, chunk)
      remaining -= chunk.count
    }
    guard fsync(fd) == 0 else { throw ArrivalRepositoryFailure.unavailable }
  }
  @discardableResult func git(_ arguments: [String], input: Data = Data(), inputFile: URL? = nil) throws -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    p.currentDirectoryURL = repo
    p.arguments = ["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", "-c", "core.hooksPath=/dev/null",
      "-c", "core.fsmonitor=false", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", "-c", "pack.threads=1"] + arguments
    p.environment = ["HOME": scratch.path, "PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1",
      "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0",
      "GIT_AUTHOR_DATE": "2026-11-26T00:00:00Z", "GIT_COMMITTER_DATE": "2026-11-26T00:00:00Z"]
    let inPath = scratch.appendingPathComponent(UUID().uuidString)
    let outPath = scratch.appendingPathComponent(UUID().uuidString)
    if inputFile == nil { try input.write(to: inPath) }
    try Data().write(to: outPath)
    defer { if inputFile == nil { try? FileManager.default.removeItem(at: inPath) }; try? FileManager.default.removeItem(at: outPath) }
    let stdin = try FileHandle(forReadingFrom: inputFile ?? inPath)
    let stdout = try FileHandle(forWritingTo: outPath)
    defer { try? stdin.close(); try? stdout.close() }
    p.standardInput = stdin
    p.standardOutput = stdout
    p.standardError = FileHandle.nullDevice
    try p.run()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw ArrivalRepositoryFailure.unavailable }
    return try Data(contentsOf: outPath)
  }
  func text(_ arguments: [String], input: Data = Data()) throws -> String {
    String(decoding: try git(arguments, input: input), as: UTF8.self).trimmingCharacters(in: .newlines)
  }
}
