import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// G17 source-only declarations for the joined proof (written, not run). Every home, chat byte,
/// account and key below is synthetic and lives in a temporary folder. The archive, home planner,
/// home-key table, branch registry, enumerator, B1 capture authority and W4 attachment authority
/// are the real owners; only the content codec is a fixture.
final class ArrivalG17Tests: XCTestCase, @unchecked Sendable {

  // MARK: Every approved home kind has explicit original coverage

  func testDefaultInactiveLoginAgentAndContinuedHomesAllHaveCompleteCoverage() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    let defaults = scratch.root.appendingPathComponent("default-home")
    let inactive = scratch.root.appendingPathComponent("profiles/work")
    let logins = scratch.root.appendingPathComponent("account-logins"), agents = scratch.root.appendingPathComponent("agents")
    let login = logins.appendingPathComponent("login-a"), agent = agents.appendingPathComponent("agent-1")
    let branches = try BackendCloudConversationBranches(directory: scratch.account("branches"), subjectHash: G17Scratch.subjectHash)
    let branchID = "71000000-0000-4000-8000-000000000001"
    let continued = scratch.account("branches").appendingPathComponent("continued-home")
    try await branches.register(branchID: branchID, provider: .claude, providerHome: continued,
      branch: .init(parentManifest: "71000000-0000-4000-8000-000000000002", conversationId: "continued-chat",
        deviceId: G17Scratch.device))
    for home in [defaults, inactive, login, agent, continued] { try scratch.claudeHome(home) }
    let profile = BackendAccountProfile(id: "inactive-work", name: "Work", provider: "claude", configDir: inactive.path,
      system: false, color: "--accent", createdAt: 1)
    let selection = BackendCloudConversationHomes.ArrivalSelection(
      defaults: [.init(homeID: "default-claude", profileID: "default", provider: .claude, directory: defaults)],
      profiles: [profile], accountLogins: logins, agents: agents, approved: [],
      resolve: { url in [.init(homeID: "managed-" + url.lastPathComponent, profileID: url.lastPathComponent, provider: .claude, directory: url)] })
    let keys = try BackendCloudConversationHomeKeys(directory: scratch.account("keys"), subjectHash: G17Scratch.subjectHash)
    let inventory = try await selection.discover(keys: keys, branches: branches)
    XCTAssertEqual(Set(inventory.homes.map(\.homeID)),
      ["default-claude", "profile:inactive-work", "managed-login-a", "managed-agent-1", "branch:" + branchID])
    XCTAssertTrue(inventory.blockedSources.isEmpty)
    // Claude plans a projects folder and a history file per home: five homes, ten explicit roots.
    XCTAssertEqual(inventory.roots.count, 10)
    let cut = try await BackendCloudConversationHomes.arrivalCut(inventory, admit: { file in
      try scratch.captured(file, bytes: Data(contentsOf: file.root.directory.appendingPathComponent(file.relativePath)))
    }, check: {})
    XCTAssertTrue(cut.inventory.complete)
    XCTAssertEqual(cut.inventory.sources.count, 10)
    XCTAssertEqual(Set(cut.evidence.map(\.sourceId)), Set(inventory.roots.map(\.sourceID)))
    for fact in cut.evidence {
      guard case .complete(let items, let bytes, let root) = fact.coverage else { return XCTFail("every approved root is complete") }
      XCTAssertEqual(items, 1)
      XCTAssertGreaterThan(bytes, 0)
      XCTAssertEqual(root.count, 64)
      XCTAssertEqual(fact.kind, "chats")
    }
    let branchRoots = inventory.roots.filter { $0.branch != nil }
    XCTAssertEqual(branchRoots.count, 2, "a continued branch is its own source, never merged with its parent home")
  }

  func testHomePlannerRefusesPathShapedIdentitiesAndNonFileHomes() throws {
    var table = BackendCloudConversationHomeKeyTable()
    XCTAssertThrowsError(try BackendCloudConversationHomes.roots([
      .init(homeID: "Users/someone/.claude", profileID: "default", provider: .claude, directory: URL(fileURLWithPath: "/tmp/g17"))
    ], keys: &table), "a home identity is an owner key, never a path")
    XCTAssertThrowsError(try BackendCloudConversationHomes.roots([
      .init(homeID: "remote", profileID: "default", provider: .claude, directory: URL(string: "https://example.invalid/home")!)
    ], keys: &table))
    XCTAssertThrowsError(try BackendCloudConversationHomes.roots([
      .init(homeID: "home a", profileID: "default", provider: .claude, directory: URL(fileURLWithPath: "/tmp/g17"))
    ], keys: &table))
  }

  func testHomeKeyTableIsReadBackAndKeepsSourceIdentityAcrossRestart() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    let home = BackendCloudConversationHome(homeID: "owned-login", profileID: "inactive", provider: .claude,
      directory: scratch.root.appendingPathComponent("home"))
    let first = try await BackendCloudConversationHomeKeys(directory: scratch.account("keys"), subjectHash: G17Scratch.subjectHash).roots([home])
    XCTAssertTrue(FileManager.default.fileExists(atPath: scratch.account("keys").appendingPathComponent("home-keys.json").path))
    let moved = BackendCloudConversationHome(homeID: "owned-login", profileID: "inactive", provider: .claude,
      directory: scratch.root.appendingPathComponent("moved"))
    let second = try await BackendCloudConversationHomeKeys(directory: scratch.account("keys"), subjectHash: G17Scratch.subjectHash).roots([moved])
    XCTAssertEqual(first.map(\.sourceID).sorted(), second.map(\.sourceID).sorted())
  }

  // MARK: Failed, unreadable or declined homes are never complete zero

  func testMissingHomeIsFailedWhileATrulyEmptyHomeIsCompleteZero() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    let empty = scratch.root.appendingPathComponent("empty")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    let inventory = BackendCloudConversationHomeInventory(homes: [], roots: [
      .init(sourceID: "conversation-empty", profileID: "default", provider: .claude, directory: empty),
      .init(sourceID: "conversation-missing", profileID: "default", provider: .claude, directory: scratch.root.appendingPathComponent("missing"))
    ], blockedSources: [])
    let cut = try await BackendCloudConversationHomes.arrivalCut(inventory, admit: { _ in
      XCTFail("no file exists to admit"); return nil
    }, check: {})
    XCTAssertFalse(cut.inventory.complete)
    let byID = Dictionary(grouping: cut.evidence, by: \.sourceId)
    guard case .complete(0, 0, _) = try XCTUnwrap(byID["conversation-empty"]?.first).coverage else { return XCTFail("explicit empty root") }
    guard case .failed = try XCTUnwrap(byID["conversation-missing"]?.first).coverage else { return XCTFail("missing is not empty") }
  }

  func testUnreadableHomeCannotEraseTheKnownRawBranchInCustody() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    let content = G17Content(), archive = try scratch.archive(content)
    let file = try scratch.write(Data("kept original\n".utf8), relative: "home/projects/p/chat.jsonl")
    let found = try await scratch.enumerated(home: "home")
    let admitted = try await archive.arrivalAdmit(scratch.fresh(found),
      authority: scratch.authority(), files: scratch.files())
    try FileManager.default.removeItem(at: file.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())
    let inventory = BackendCloudConversationHomeInventory(homes: [], roots: [found.root], blockedSources: [])
    let cut = try await BackendCloudConversationHomes.arrivalCut(inventory, admit: { _ in nil }, check: {})
    XCTAssertFalse(cut.inventory.complete)
    XCTAssertTrue(cut.inventory.sources.isEmpty)
    guard case .failed = try XCTUnwrap(cut.evidence.first).coverage else { return XCTFail("an unreadable home is not complete zero") }
    let material = try await archive.arrivalRawMaterial(manifestID: admitted.original.versionId)
    XCTAssertEqual(try material.raw.read(0, 64), Data("kept original\n".utf8))
  }

  func testBlockedManagedHomeFailsEveryRootOfTheCut() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    _ = try scratch.write(Data("raw\n".utf8), relative: "home/projects/p/chat.jsonl")
    let found = try await scratch.enumerated(home: "home")
    let inventory = BackendCloudConversationHomeInventory(homes: [], roots: [found.root],
      blockedSources: ["A managed home could not be resolved completely."])
    let cut = try await BackendCloudConversationHomes.arrivalCut(inventory, admit: { file in
      try scratch.captured(file, bytes: Data("raw\n".utf8))
    }, check: {})
    XCTAssertFalse(cut.inventory.complete)
    XCTAssertTrue(cut.evidence.allSatisfy { if case .failed = $0.coverage { true } else { false } })
  }

  func testLocalChoiceResolverFailureAndSubstitutedFileAreFailedNotComplete() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    _ = try scratch.write(Data("one\n".utf8), relative: "a/projects/p/one.jsonl")
    _ = try scratch.write(Data("two\n".utf8), relative: "b/projects/p/two.jsonl")
    _ = try scratch.write(Data("three\n".utf8), relative: "c/projects/p/three.jsonl")
    let a = try await scratch.enumerated(home: "a", source: "conversation-a")
    let b = try await scratch.enumerated(home: "b", source: "conversation-b")
    let c = try await scratch.enumerated(home: "c", source: "conversation-c")
    let inventory = BackendCloudConversationHomeInventory(homes: [], roots: [a.root, b.root, c.root], blockedSources: [])
    let cut = try await BackendCloudConversationHomes.arrivalCut(inventory, admit: { file in
      switch file.root.sourceID {
      case "conversation-a": return nil  // local opt-out keeps known Cloud heads
      case "conversation-b": throw CloudFailure.unavailable
      default: return try scratch.captured(a, bytes: Data("one\n".utf8))  // a resolver may not swap files
      }
    }, check: {})
    XCTAssertFalse(cut.inventory.complete)
    XCTAssertTrue(cut.inventory.sources.isEmpty)
    XCTAssertEqual(cut.evidence.count, 3)
    XCTAssertTrue(cut.evidence.allSatisfy { if case .failed = $0.coverage { true } else { false } })
  }

  func testCancellationIsNeverSwallowedAsAFailedRoot() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    _ = try scratch.write(Data("raw\n".utf8), relative: "home/projects/p/chat.jsonl")
    let found = try await scratch.enumerated(home: "home")
    let inventory = BackendCloudConversationHomeInventory(homes: [], roots: [found.root], blockedSources: [])
    do {
      _ = try await BackendCloudConversationHomes.arrivalCut(inventory, admit: { _ in throw CancellationError() }, check: {})
      XCTFail("cancellation propagates")
    } catch is CancellationError {}
    do {
      _ = try await BackendCloudConversationHomes.arrivalCut(inventory, admit: { _ in nil }, check: { throw CancellationError() })
      XCTFail("a stopped attachment cannot publish a cut")
    } catch is CancellationError {}
  }

  // MARK: Pinned raw identity, multi-GB-shaped lengths and project partitions

  func testEvidenceSumsMultiGigabyteOriginalsAndRefusesOverflow() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    _ = try scratch.write(Data("a\n".utf8), relative: "home/projects/p/a.jsonl")
    _ = try scratch.write(Data("b\n".utf8), relative: "home/projects/p/b.jsonl")
    let root = try await scratch.enumerated(home: "home").root
    let inventory = BackendCloudConversationHomeInventory(homes: [], roots: [root], blockedSources: [])
    let large: [String: Int64] = ["a.jsonl": 5_000_000_000, "b.jsonl": 6_000_000_123]
    let cut = try await BackendCloudConversationHomes.arrivalCut(inventory, admit: { file in
      try scratch.captured(file, bytes: Data(), length: large[URL(fileURLWithPath: file.relativePath).lastPathComponent]!)
    }, check: {})
    guard case .complete(2, 11_000_000_123, _) = try XCTUnwrap(cut.evidence.first).coverage else { return XCTFail("exact Int64 totals") }
    do {
      _ = try await BackendCloudConversationHomes.arrivalCut(inventory, admit: { file in
        try scratch.captured(file, bytes: Data(), length: Int64.max / 2 + 1)
      }, check: {})
      XCTFail("an overflowing total is not a coverage claim")
    } catch BackendArrivalChats.Failure.invalidRange {}
  }

  func testProjectPartitionsComeFromResolvedIdentityNotFolderNames() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    _ = try scratch.write(Data("a\n".utf8), relative: "home/projects/-Users-x-alpha/a.jsonl")
    _ = try scratch.write(Data("b\n".utf8), relative: "home/projects/-Users-x-alpha/b.jsonl")
    let root = try await scratch.enumerated(home: "home").root
    let inventory = BackendCloudConversationHomeInventory(homes: [], roots: [root], blockedSources: [])
    let cut = try await BackendCloudConversationHomes.arrivalCut(inventory, admit: { file in
      let project = file.relativePath.hasSuffix("a.jsonl") ? "project-one" : "project-two"
      return try scratch.captured(file, bytes: Data(contentsOf: file.root.directory.appendingPathComponent(file.relativePath)),
        directory: PortablePath(anchor: .project, projectId: project, rootId: "root", segments: ["src"]))
    }, check: {})
    XCTAssertEqual(Set(cut.evidence.map(\.projectId)), ["project-one", "project-two"])
    XCTAssertTrue(cut.inventory.complete)
  }

  func testMultiChunkOriginalKeepsExactLengthAndCrossChunkReads() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    let width = BackendArrivalChatPaths.bufferBytes
    var bytes = Data(count: width * 2 + 17)
    for index in bytes.indices { bytes[index] = UInt8(truncatingIfNeeded: index &* 31 &+ 7) }
    _ = try scratch.write(bytes, relative: "home/projects/p/large.jsonl")
    let file = try await scratch.enumerated(home: "home")
    let archive = try scratch.archive(G17Content())
    let admitted = try await archive.arrivalAdmit(scratch.fresh(file), authority: scratch.authority(), files: scratch.files())
    XCTAssertEqual(admitted.original.byteLength, Int64(bytes.count))
    XCTAssertEqual(admitted.original.rawSha256, CloudSyncBytes.hash(bytes))
    XCTAssertEqual(admitted.original.rawReferences.count, 3)
    XCTAssertEqual(admitted.original.originDeviceId, G17Scratch.device)
    let material = try await archive.arrivalRawMaterial(manifestID: admitted.original.versionId)
    XCTAssertEqual(material.raw.length, Int64(bytes.count))
    XCTAssertEqual(try material.raw.read(Int64(width - 5), 10), bytes.subdata(in: (width - 5)..<(width + 5)))
    XCTAssertEqual(material.original.payload.raw["chunkBytes"].number, Double(width))
  }

  // MARK: Causal losers and imported originals stay in archive custody across restart

  func testAppendIsACausalSuccessorAndTheLoserSurvivesRestart() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    let content = G17Content()
    let path = try scratch.write(Data("first\n".utf8), relative: "home/projects/p/chat.jsonl")
    let first = try await scratch.archive(content).arrivalAdmit(
      scratch.fresh(scratch.enumerated(home: "home")), authority: scratch.authority(), files: scratch.files())
    try Data("first\nsecond\n".utf8).write(to: path)
    let archive = try scratch.archive(content)
    let second = try await archive.arrivalAdmit(
      scratch.fresh(scratch.enumerated(home: "home")), authority: scratch.authority(), files: scratch.files())
    XCTAssertEqual(second.original.parents, [first.original.versionId])
    XCTAssertNotEqual(second.original.versionId, first.original.versionId)
    // A fresh process reads the same custody: loser bytes and the current head, without reminting.
    let restarted = try scratch.archive(content)
    let loser = try await restarted.arrivalRawMaterial(manifestID: first.original.versionId)
    XCTAssertEqual(try loser.raw.read(0, 64), Data("first\n".utf8))
    let again = try await restarted.arrivalAdmit(
      scratch.fresh(scratch.enumerated(home: "home")), authority: scratch.authority(), files: scratch.files())
    XCTAssertEqual(again, second)
  }

  func testImportedOriginalIsRetainedExactlyAndNeverRemintedByTheCapturingDevice() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    let content = G17Content(), archive = try scratch.archive(content)
    let bytes = Data("imported\n".utf8)
    _ = try scratch.write(bytes, relative: "home/projects/p/chat.jsonl")
    let file = try await scratch.enumerated(home: "home")
    let minted = try await archive.arrivalAdmit(scratch.fresh(file), authority: scratch.authority(), files: scratch.files())
    let otherMac = "71000000-0000-4000-8000-0000000000ee"
    let carried = try await archive.arrivalAdmit(scratch.fresh(file, original: minted.original),
      authority: scratch.authority(device: otherMac), files: scratch.files())
    XCTAssertEqual(carried.original, minted.original)
    XCTAssertEqual(carried.original.originDeviceId, G17Scratch.device)
    // The same claim against an archive that never retained its manifest is refused, not adopted.
    let stranger = try BackendCloudConversationArchive(directory: scratch.account("archive-other"), content: content,
      subjectHash: G17Scratch.subjectHash)
    do {
      _ = try await stranger.arrivalAdmit(scratch.fresh(file, original: minted.original),
        authority: scratch.authority(), files: scratch.files())
      XCTFail("an original outside custody cannot be admitted")
    } catch {}
  }

  func testWrongOriginalHashIsRefused() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    let content = G17Content(), archive = try scratch.archive(content)
    let bytes = Data("exact\n".utf8)
    _ = try scratch.write(bytes, relative: "home/projects/p/chat.jsonl")
    let file = try await scratch.enumerated(home: "home")
    let minted = try await archive.arrivalAdmit(scratch.fresh(file), authority: scratch.authority(), files: scratch.files())
    let o = minted.original
    let forged = try BackendArrivalChats.Original(versionId: o.versionId, parents: o.parents, originDeviceId: o.originDeviceId,
      modifiedAt: o.modifiedAt, keyEpoch: o.keyEpoch, rawSha256: CloudSyncBytes.hash(Data("other\n".utf8)),
      byteLength: o.byteLength, archiveOperation: o.archiveOperation, rawReferences: o.rawReferences)
    do {
      _ = try await archive.arrivalAdmit(scratch.fresh(file, original: forged), authority: scratch.authority(), files: scratch.files())
      XCTFail("a forged original hash cannot be admitted")
    } catch BackendCloudConversationArchive.ArrivalFailure.invalidOriginal {}
  }

  // MARK: Account, attachment and binding authority

  func testWrongAccountCannotEnterTheArchive() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    _ = try scratch.write(Data("raw\n".utf8), relative: "home/projects/p/chat.jsonl")
    let file = try await scratch.enumerated(home: "home")
    let foreign = BackendArrivalW4AI.Authority(subject: "another-synthetic-account", deviceId: G17Scratch.device,
      lifetime: scratch.lease, check: {})
    do {
      _ = try await scratch.archive(G17Content()).arrivalAdmit(scratch.fresh(file),
        authority: foreign, files: scratch.files())
      XCTFail("a foreign account is refused")
    } catch BackendCloudConversationArchive.ArrivalFailure.wrongAccount {}
  }

  func testAttachmentStoppedAtTheFinalCommitLeavesNoManifestAndReplaysToOneOriginal() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    let content = G17Content(), archive = try scratch.archive(content)
    let bytes = Data("commit\n".utf8)
    _ = try scratch.write(bytes, relative: "home/projects/p/chat.jsonl")
    let file = try await scratch.enumerated(home: "home")
    let doomed = scratch.authority()
    // The trap fires only once a sealed chunk is durable: that is the manifest's final commit.
    let trapped = scratch.files(check: { if scratch.hasSealedChunk() { doomed.stop() } })
    do {
      _ = try await archive.arrivalAdmit(scratch.fresh(file), authority: doomed, files: trapped)
      XCTFail("a stopped attachment cannot commit")
    } catch is CancellationError {}
    let empty = try await archive.manifests()
    XCTAssertTrue(empty.isEmpty)
    XCTAssertTrue(scratch.hasSealedChunk(), "the retained chunk is replayable, not discarded")
    let replay = try await archive.arrivalAdmit(scratch.fresh(file), authority: scratch.authority(), files: scratch.files())
    let heads = try await archive.manifests()
    XCTAssertEqual(heads.map(\.opId), [replay.original.versionId])
  }

  func testAccountRevokedAtTheFinalCommitLeavesNoManifest() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    let archive = try scratch.archive(G17Content())
    let bytes = Data("account\n".utf8)
    _ = try scratch.write(bytes, relative: "home/projects/p/chat.jsonl")
    let file = try await scratch.enumerated(home: "home")
    let account = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW4AI.Authority(subject: G17Scratch.subject, deviceId: G17Scratch.device, lifetime: account, check: {})
    // No B1 account lease here, so the account is acquired by the archive's own final commit.
    let trapped = scratch.files(accountLease: false, check: { if scratch.hasSealedChunk() { account.invalidate() } })
    do {
      _ = try await archive.arrivalAdmit(scratch.fresh(file), authority: authority, files: trapped)
      XCTFail("a revoked account cannot commit")
    } catch is CancellationError {}
    let heads = try await archive.manifests()
    XCTAssertTrue(heads.isEmpty)
  }

  func testUnboundArchiveIsInertForOffLegacyFreeAndAbsentOwners() async throws {
    let scratch = try G17Scratch()
    defer { scratch.remove() }
    let archive = try scratch.archive(G17Content())
    do {
      _ = try await archive.arrivalEvidence(authority: scratch.authority())
      XCTFail("no authenticated enabled binding means unavailable, never empty complete")
    } catch BackendCloudConversationArchive.ArrivalFailure.unavailable {}
    // Detach for a lifetime that never bound is a no-op and cannot create a binding.
    await archive.arrivalDetach(lifetime: CloudArrivalWriteLifetime())
    do {
      _ = try await archive.arrivalEvidence(authority: scratch.authority())
      XCTFail("still unavailable")
    } catch BackendCloudConversationArchive.ArrivalFailure.unavailable {}
  }

  func testLegacyChunkCannotCarryAForgedCustodyId() throws {
    let file = String(repeating: "a", count: 64)
    let entry = CloudConversationChunkEntry(offset: 0, length: 4, hash: CloudSyncBytes.hash(Data("raw\n".utf8)))
    func chunk(custody: String?, blob: String) throws -> CloudOperation {
      let ref = CloudBlobRef(blobId: blob, sha256: String(repeating: "b", count: 64), md5: String(repeating: "c", count: 32),
        bytes: 10, storageClass: .brain, purpose: .brain, keyEpoch: 1)
      var fields: [NativeRPCValue.Field] = [.init("v", .number(1)), .init("kind", .string("chunk")),
        .init("provider", .string("claude")), .init("fileId", .string(file)), .init("offset", .string("0")),
        .init("length", .number(4)), .init("plainHash", .string(entry.hash))]
      if let custody { fields.append(.init("custodyId", .string(custody))) }
      fields.append(.init("blob", try NativeRPCValue.parseJSON(JSONEncoder().encode(ref))))
      let value = CloudValue(.object(fields))
      let id = try CloudConversationIdentity.chunkOperation(fileID: file, entry: entry)
      return CloudOperation(v: 1, opId: id, originDevice: G17Scratch.device, domain: "conversations-claude",
        entityId: CloudConversationIdentity.chunkEntity(fileID: file, entry: entry), revision: id, parents: [], kind: .append,
        source: .init(sourceId: "conversation-a", recordId: file, offset: 0), createdAt: 0,
        payload: value, payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(value)))
    }
    let custody = "71000000-0000-4000-8000-0000000000cc"
    XCTAssertNoThrow(try BackendCloudConversationArchive.validate(chunk(custody: custody, blob: custody)))
    XCTAssertThrowsError(try BackendCloudConversationArchive.validate(chunk(custody: custody, blob: "71000000-0000-4000-8000-0000000000dd")))
    XCTAssertThrowsError(try BackendCloudConversationArchive.validate(chunk(custody: "not-a-uuid", blob: "not-a-uuid")))
  }
}

private final class G17Scratch: @unchecked Sendable {
  static let subject = "synthetic-g17-account"
  static let subjectHash = CloudSyncBytes.hash(Data(subject.utf8))
  static let device = "71000000-0000-4000-8000-000000000017"
  static let conversation = "71000000-0000-4000-8000-000000000027"
  let root: URL
  let lease = CloudArrivalWriteLifetime()
  let locks: BackendArrivalB1FileAuthority.Locks
  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g17-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    locks = .init(directory: root.appendingPathComponent("locks"))
  }
  func remove() { try? FileManager.default.removeItem(at: root) }
  func account(_ name: String) -> URL { root.appendingPathComponent("cloud/" + Self.subjectHash + "/" + name) }
  func write(_ bytes: Data, relative: String) throws -> URL {
    let file = root.appendingPathComponent(relative)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try bytes.write(to: file)
    return file
  }
  func claudeHome(_ home: URL) throws {
    try FileManager.default.createDirectory(at: home.appendingPathComponent("projects/p"), withIntermediateDirectories: true)
    try Data("{\"turn\":1}\n".utf8).write(to: home.appendingPathComponent("projects/p/chat.jsonl"))
    try Data("{\"history\":1}\n".utf8).write(to: home.appendingPathComponent("history.jsonl"))
  }
  func archive(_ content: G17Content) throws -> BackendCloudConversationArchive {
    try .init(directory: account("archive"), content: content, subjectHash: Self.subjectHash)
  }
  func hasSealedChunk() -> Bool {
    ((try? FileManager.default.contentsOfDirectory(atPath: account("archive").path)) ?? []).contains { $0.hasSuffix(".envelope") }
  }
  func authority(device: String = G17Scratch.device) -> BackendArrivalW4AI.Authority {
    .init(subject: Self.subject, deviceId: device, lifetime: lease, check: {})
  }
  /// The real B1 capture authority over a synthetic home and real advisory locks. Without the
  /// account lease, the archive's own final commit acquires the account itself.
  func files(accountLease: Bool = true, check: @escaping @Sendable () throws -> Void = {}) -> BackendArrivalB1FileAuthority {
    let binding = BackendArrivalB1FileAuthority.Binding(roots: [root], exclusion: .init(),
      account: accountLease ? lease : nil, check: check)
    return .init(locks: locks, source: { _ in binding }, destination: { _, _ in binding }, repository: { _, _ in binding })
  }
  /// The first file of one claude projects root, as the real enumerator reports it.
  func enumerated(home: String, source: String = "conversation-home") async throws -> CloudConversationFile {
    let cursor = try CloudConversationEnumerator(roots: [.init(sourceID: source, profileID: "inactive", provider: .claude,
      directory: root.appendingPathComponent(home + "/projects"), relativePrefix: "projects")])
    let found = try await cursor.next()
    return try XCTUnwrap(found)
  }
  /// A not-yet-admitted source (original nil), or one carrying an exact imported original.
  func fresh(_ file: CloudConversationFile, original: BackendArrivalChats.Original? = nil) -> BackendArrivalChats.Source {
    .init(recordId: CloudSyncBytes.hash(Data((file.root.sourceID + "\0" + file.relativePath).utf8)),
      homeId: "home-" + file.root.profileID, file: file, conversationId: Self.conversation,
      workingDirectory: Self.home, format: .opaque, layout: "raw.bin", original: original)
  }
  /// What the archive's admit hands to the cut: the same file with its retained original.
  func captured(_ file: CloudConversationFile, bytes: Data, length: Int64? = nil,
    directory: PortablePath? = nil) throws -> BackendArrivalChats.Source {
    let original = try BackendArrivalChats.Original(versionId: "71000000-0000-4000-8000-000000000037", parents: [],
      originDeviceId: Self.device, modifiedAt: 1, keyEpoch: 1, rawSha256: CloudSyncBytes.hash(bytes),
      byteLength: length ?? Int64(bytes.count))
    return .init(recordId: CloudSyncBytes.hash(Data((file.root.sourceID + "\0" + file.relativePath).utf8)),
      homeId: "home-" + file.root.profileID, file: file, conversationId: Self.conversation,
      workingDirectory: directory ?? Self.home, format: .opaque, layout: "raw.bin", original: original)
  }
  static let home = try! PortablePath(anchor: .home)
}

/// Only the content codec is a fixture: an identity seal with an explicit suite tag.
private actor G17Content: CloudContentPort {
  func state(storageClass: CloudStorageClass) -> CloudContentState { .init(available: true, epoch: 1, reason: nil) }
  func seal(_ bytes: Data, blobId: String, storageClass: CloudStorageClass, purpose: CloudPurpose, epoch: Int,
    codec: CloudContentCodec) throws -> CloudContentEnvelope {
    .init(v: 1, suite: "g17-fixture", storageClass: storageClass, purpose: purpose, epoch: epoch, blobId: blobId,
      codec: .identity, plainBytes: Int64(bytes.count), nonce: "fixture", ciphertext: bytes.base64EncodedString(), tag: "fixture")
  }
  func open(_ envelope: CloudContentEnvelope) throws -> Data {
    guard envelope.suite == "g17-fixture", let bytes = Data(base64Encoded: envelope.ciphertext),
      bytes.count == envelope.plainBytes else { throw CloudFailure.checksumMismatch }
    return bytes
  }
}
