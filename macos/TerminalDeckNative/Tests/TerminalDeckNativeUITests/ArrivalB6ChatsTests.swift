import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

/// Source-only declarations for the later joined proof. Every byte and key below is synthetic.
final class ArrivalB6ChatsTests: XCTestCase, @unchecked Sendable {
  func testAliasProfilesExportOnePhysicalHome() throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    var keys = BackendCloudConversationHomeKeyTable()
    let roots = try BackendCloudConversationHomes.roots([
      .init(homeID: "login-one", profileID: "inactive", provider: .claude, directory: scratch.root),
      .init(homeID: "login-two", profileID: "active", provider: .claude, directory: scratch.root)
    ], keys: &keys)
    XCTAssertEqual(roots.count, 2)
    XCTAssertTrue(roots.allSatisfy { Set($0.profileIDs) == ["active", "inactive"] })
  }

  func testMovingAHomeRetainsTheDurableSourceIdentity() async throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let table = try BackendCloudConversationHomeKeys(directory: scratch.account("keys"), subjectHash: B6ChatScratch.subjectHash)
    let first = try await table.roots([.init(homeID: "owned-login", profileID: "inactive", provider: .codex, directory: scratch.root.appendingPathComponent("before"))])
    let second = try await table.roots([.init(homeID: "owned-login", profileID: "inactive", provider: .codex, directory: scratch.root.appendingPathComponent("after"))])
    XCTAssertEqual(first.map(\.sourceID), second.map(\.sourceID))
  }

  func testExplicitEmptyRootAndMissingRootHaveDifferentCoverage() async throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let empty = scratch.root.appendingPathComponent("empty")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    let roots: [CloudConversationRoot] = [
      .init(sourceID: "empty", profileID: "default", provider: .claude, directory: empty),
      .init(sourceID: "missing", profileID: "default", provider: .claude, directory: scratch.root.appendingPathComponent("missing"))
    ]
    let cursor = try CloudConversationEnumerator(roots: roots)
    while try await cursor.next() != nil {}
    let completed = await cursor.completedSources()
    XCTAssertTrue(completed.contains("empty"))
    XCTAssertFalse(completed.contains("missing"))
  }

  func testManagedHomeResolverFailureCannotBecomeEmptyCoverage() async throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let logins = scratch.root.appendingPathComponent("logins"), agents = scratch.root.appendingPathComponent("agents")
    try FileManager.default.createDirectory(at: logins.appendingPathComponent("inactive"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
    let result = try await BackendCloudConversationHomes.discover(defaultHomes: [], profiles: [],
      accountLoginsRoot: logins, agentHomesRoot: agents, approvedRemoteHomes: [], resolveOwnedHome: { _ in throw CloudFailure.unavailable })
    XCTAssertFalse(result.blockedSources.isEmpty)
    XCTAssertTrue(result.homes.isEmpty)
  }

  func testArchivePinsOriginalRevisionAndHistoricalEpochReferences() async throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let content = B6ChatContent(), archive = try scratch.archive(content)
    let file = try scratch.write(Data("old\n".utf8), relative: "source/project/main.jsonl")
    let first = try await scratch.transfer(archive: archive, content: content, chunkBytes: 4)
    let manifest = try XCTUnwrap(first.last { $0.payload.raw["kind"].string == "file" })
    let pinned = try await archive.arrivalRawMaterial(manifestID: manifest.opId)
    await content.setEpoch(2)
    try Data("old\nnew\n".utf8).write(to: file, options: .atomic)
    let second = try await scratch.transfer(archive: archive, content: content, chunkBytes: 4)
    let latest = try XCTUnwrap(second.last { $0.payload.raw["kind"].string == "file" })
    let material = try await archive.arrivalRawMaterial(manifestID: latest.opId)
    XCTAssertEqual(material.original.parents, [manifest.opId])
    XCTAssertEqual(try pinned.raw.read(0, 20), Data("old\n".utf8))
    XCTAssertEqual(Set(material.references.map { $0.blob.keyEpoch }), [1, 2])
    let original = try material.arrivalOriginal(keyEpoch: 2)
    XCTAssertEqual(original.archiveOperation, latest)
    XCTAssertEqual(original.rawReferences, material.references.map(\.blob))
    XCTAssertEqual(original.versionId, latest.revision)
    XCTAssertEqual(original.parents, latest.parents)
  }

  func testArchivePinRejectsAtomicChunkReplacement() async throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let content = B6ChatContent(), archive = try scratch.archive(content)
    _ = try scratch.write(Data("native raw\n".utf8), relative: "source/project/main.jsonl")
    let operations = try await scratch.transfer(archive: archive, content: content)
    let manifest = try XCTUnwrap(operations.last { $0.payload.raw["kind"].string == "file" })
    let material = try await archive.arrivalRawMaterial(manifestID: manifest.opId)
    let blob = try XCTUnwrap(material.references.first?.blob.blobId)
    try Data("different\n".utf8).write(to: scratch.account("archive").appendingPathComponent(blob + ".bytes"), options: .atomic)
    XCTAssertThrowsError(try material.raw.read(0, 4))
  }

  func testArchiveImportCancelledAtTheActualFinalWriterKeepsNoManifest() async throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let content = B6ChatContent(), archive = try scratch.archive(content)
    _ = try scratch.write(Data("native\n".utf8), relative: "source/project/main.jsonl")
    let page = try await scratch.exportAll(content: content)
    let staged = try await archive.prepare(page.operations, files: page.files)
    let lifetime = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW4AI.Authority(subject: B6ChatScratch.subject, deviceId: B6ChatScratch.device, lifetime: lifetime, check: {})
    authority.stop()
    do {
      _ = try await archive.apply(page.operations, staged: staged, authority: authority)
      XCTFail("A detached attachment cannot commit raw references")
    } catch is CancellationError {}
    let manifests = try await archive.manifests()
    XCTAssertTrue(manifests.isEmpty)
  }

  func testArchiveRejectsTheWrongAccountAtItsWriter() async throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let archive = try scratch.archive(B6ChatContent())
    let authority = BackendArrivalW4AI.Authority(subject: "another-synthetic-account", deviceId: B6ChatScratch.device,
      lifetime: .init(), check: {})
    do {
      _ = try await archive.apply([], staged: [:], authority: authority)
      XCTFail("A foreign account cannot enter this archive")
    } catch let error as CloudFailure { XCTAssertEqual(error, .unsafeConfiguration) }
  }

  func testPinnedNativeMediaReadsStayBoundedForLargeFiles() throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let file = try scratch.write(Data(), relative: "media/large.bin")
    let handle = try FileHandle(forWritingTo: file)
    let length = UInt64(CloudArrivalBundle.maximumFileSliceBytes) + 37
    try handle.truncate(atOffset: length)
    try handle.close()
    let raw = try BackendArrivalAppChats.openRaw(root: scratch.root, relative: "media/large.bin")
    XCTAssertEqual(raw.length, Int64(length))
    XCTAssertEqual(try raw.read(0, Int.max).count, BackendArrivalChatPaths.bufferBytes)
    XCTAssertEqual(try raw.read(raw.length - 3, 1024).count, 3)
    XCTAssertTrue(try raw.read(raw.length, 1).isEmpty)
  }

  func testNativeRawPinRejectsAnInPlaceEdit() throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let file = try scratch.write(Data("unchanged".utf8), relative: "media/file.bin")
    let raw = try BackendArrivalAppChats.openRaw(root: scratch.root, relative: "media/file.bin")
    let writer = try FileHandle(forWritingTo: file)
    try writer.write(contentsOf: Data("different".utf8))
    try writer.close()
    XCTAssertFalse(try raw.unchanged())
  }

  func testHootSuppliesOriginalNativeBytesIncludingInertRuntimeFields() async throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let bytes = Data("{\"version\":1,\"conversationId\":\"saved-chat\",\"provider\":\"claude\",\"events\":[],\"busy\":true,\"queuedMessages\":[]}".utf8)
    let file = try scratch.write(bytes, relative: "hoot/chat.json")
    let store = try BackendHootChatStore(file: file, retainAllHistory: true)
    let material = try await store.arrivalRawMaterial()
    XCTAssertEqual(material.conversationID, "saved-chat")
    XCTAssertEqual(try material.raw.read(0, bytes.count), bytes)
    XCTAssertEqual(try Data(contentsOf: file), bytes)
  }

  func testImportedProviderOriginalIsNotRemintedByTheCapturingDevice() async throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let bytes = Data("exact raw bytes\n".utf8)
    let original = try B6ChatScratch.original(bytes: bytes)
    let source = try await scratch.providerSource(bytes: bytes, original: original)
    let cut = try await scratch.capture(source)
    let record = try XCTUnwrap(cut.records.first)
    XCTAssertTrue(cut.complete)
    XCTAssertEqual(record.versionId, original.versionId)
    XCTAssertEqual(record.parents, original.parents)
    XCTAssertEqual(record.originDeviceId, original.originDeviceId)
    XCTAssertEqual(record.modifiedAt, original.modifiedAt)
    XCTAssertEqual(record.keyEpoch, original.keyEpoch)
    XCTAssertEqual(record.original, original)
  }

  func testOriginalByteMismatchIsWaitingAndRetainsKnownHead() async throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let bytes = Data("raw\n".utf8), wrong = try B6ChatScratch.original(bytes: Data("other\n".utf8))
    let knownSource = try await scratch.providerSource(bytes: bytes, original: B6ChatScratch.original(bytes: bytes))
    let known = try await scratch.capture(knownSource)
    let source = try await scratch.providerSource(bytes: bytes, original: wrong)
    let cut = try await scratch.capture(source, previous: known.records)
    XCTAssertFalse(cut.complete)
    XCTAssertEqual(cut.records, known.records)
    XCTAssertEqual(cut.waiting, [source.recordId])
  }

  func testAllRawChatAgesRemainInCapture() async throws {
    // Three cases: epoch-era, over thirty days, recent. No current clock participates in admission.
    for stamp in [Int64(1), 1_000_000, 1_795_000_000_000] {
      let scratch = try B6ChatScratch()
      defer { scratch.remove() }
      let bytes = Data("raw\n".utf8), original = try B6ChatScratch.original(bytes: bytes, stamp: stamp)
      let source = try await scratch.providerSource(bytes: bytes, original: original)
      let cut = try await scratch.capture(source)
      XCTAssertTrue(cut.complete)
      XCTAssertEqual(cut.records.first?.modifiedAt, stamp)
    }
  }

  func testImportedAppOriginalAndParentsSurviveTheSignedCarrier() async throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let bytes = Data("opaque attachment\n".utf8), original = try B6ChatScratch.original(bytes: bytes)
    let file = try scratch.write(bytes, relative: "media/file.bin")
    let identity = BackendArrivalAppChats.Identity(recordId: "media-one", conversationId: "chat-one", kind: .attachment,
      file: try PortablePath(anchor: .deck, segments: ["session-chats", "chat-one", "media", "file.bin"]))
    let source = BackendArrivalAppChats.Source(owner: .app, sourceId: "session-chats", relative: "media/file.bin", identity: identity,
      length: Int64(bytes.count), modifiedAt: 900, original: original,
      open: { try BackendArrivalAppChats.openRaw(root: file.deletingLastPathComponent(), relative: file.lastPathComponent) })
    let cut = try await BackendArrivalAppChats.capture(previous: [], by: B6ChatScratch.device, keyEpoch: 9,
      ports: .init(paths: scratch.paths(), sourceIds: ["session-chats"],
        inventory: { .init(sources: [source], enumerated: ["session-chats"], complete: true) }, disposition: { _ in .active },
        store: { _, _, raw, offset, length, hash in try B6ChatScratch.slice(raw, offset: offset, length: length, hash: hash) }))
    let record = try XCTUnwrap(cut.records.first)
    XCTAssertEqual(record.original, original)
    XCTAssertEqual(record.versionId, original.versionId)
    XCTAssertEqual(record.parents, original.parents)
    XCTAssertEqual(try BackendArrivalAppChats.decode(record.entry()), record)
  }

  func testNativeResumeFailureCannotBecomeAVerifiedPlacement() async throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let conversation = "60000000-0000-4000-8000-000000000046"
    let bytes = try NativeRPCValue.object([.init("sessionId", .string(conversation)), .init("cwd", .string(scratch.root.path)),
      .init("type", .string("user")), .init("message", .object([.init("role", .string("user")), .init("content", .string("Retained words"))]))]).encodedJSON() + Data([10])
    let source = try await scratch.providerSource(bytes: bytes, original: B6ChatScratch.original(bytes: bytes), format: .claudeJSONL)
    let cut = try await scratch.capture(source)
    let record = try XCTUnwrap(cut.records.first)
    let paths = try scratch.paths(), home = try PortablePath(anchor: .home, segments: ["native-target"])
    let branch = try PortablePath(anchor: .home, segments: ["native-branch"])
    let raw = try BackendArrivalChats.open(source)
    let receive = BackendArrivalChats.ReceivePorts(read: raw.read, write: { _, _ in throw CloudFailure.unavailable },
      fetch: { _ in throw CloudFailure.unavailable })
    do {
      _ = try await BackendArrivalChats.place(record, ports: .init(paths: paths, disposition: { _ in .required },
        target: { _ in .init(home: home, branchHome: branch, localHead: nil, revision: "native-cut") },
        raw: { _ in receive }, retain: { _ in }, commit: { _ in },
        readBack: { _ in .init(normalizedSha256: record.normalizedSha256, resumeFound: false) }))
      XCTFail("A native lookup failure cannot report arrival")
    } catch let error as BackendArrivalChats.Failure { XCTAssertEqual(error, .ownerVerification) }
  }

  func testIndependentReadbackMismatchCannotBecomeAVerifiedPlacement() async throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let bytes = Data("native raw\n".utf8)
    let source = try await scratch.providerSource(bytes: bytes, original: B6ChatScratch.original(bytes: bytes))
    let cut = try await scratch.capture(source)
    let record = try XCTUnwrap(cut.records.first), paths = try scratch.paths()
    let raw = try BackendArrivalChats.open(source)
    let home = try PortablePath(anchor: .home, segments: ["target"]), branch = try PortablePath(anchor: .home, segments: ["branch"])
    do {
      _ = try await BackendArrivalChats.place(record, ports: .init(paths: paths, disposition: { _ in .required },
        target: { _ in .init(home: home, branchHome: branch, localHead: nil, revision: "cut") },
        raw: { _ in .init(read: raw.read, write: { _, _ in throw CloudFailure.unavailable }, fetch: { _ in throw CloudFailure.unavailable }) },
        retain: { _ in }, commit: { _ in }, readBack: { _ in .init(normalizedSha256: String(repeating: "0", count: 64), resumeFound: true) }))
      XCTFail("An echoed input is not independent readback")
    } catch let error as BackendArrivalChats.Failure { XCTAssertEqual(error, .ownerVerification) }
  }

  func testUnboundedLogicalAttachmentSplitsIntoBoundedPinnedRanges() async throws {
    let maximum = CloudArrivalBundle.maximumFileSliceBytes
    let length = Int64(maximum) * 2 + 37
    let read: @Sendable (Int64, Int) throws -> Data = { offset, count in
      guard offset >= 0, count <= BackendArrivalChatPaths.bufferBytes else { throw CloudFailure.invalidRequest }
      return Data(repeating: 7, count: count)
    }
    var sizes: [Int] = []
    for try await range in BackendArrivalChats.stream(length: length, read: read) {
      sizes.append(range.length)
      XCTAssertLessThanOrEqual(try range.read(0, Int.max).count, BackendArrivalChatPaths.bufferBytes)
    }
    XCTAssertEqual(sizes, [maximum, maximum, 37])
  }

  func testApprovedKnowledgeProjectionOnlyChangesItsDeclaredProjectField() throws {
    let scratch = try B6ChatScratch()
    defer { scratch.remove() }
    let project = try PortablePath(anchor: .project, projectId: "registered", rootId: "root")
    let identity = BackendArrivalAppChats.Identity(recordId: "knowledge-one", conversationId: "knowledge", kind: .spec,
      file: try PortablePath(anchor: .deck, segments: ["knowledge", "project", "project.json"]), projectId: "registered", rootId: "root")
    let fields = try BackendCloudBrainFlow.arrivalPathFields(owner: .knowledge, relative: "source/project.json", identity: identity)
    XCTAssertEqual(fields, [PathField(pointer: "/project", syntax: .json, path: project)])
    let root = scratch.root.appendingPathComponent("approved-knowledge")
    let projected = try BackendCloudBrainFlow.knowledgePath(relative: "source/project.json", project: scratch.root, knowledgeRoot: root)
    XCTAssertTrue(projected.path.hasPrefix(root.path + "/"))
    XCTAssertEqual(projected.lastPathComponent, "project.json")
  }

  func testDraftRestorationCarrierIsArchiveOnlyAndNeverContainsAStartCapability() throws {
    let identity = BackendArrivalAppChats.Identity(recordId: "draft", conversationId: "chat", kind: .draft,
      file: try PortablePath(anchor: .deck, segments: ["chat-outgoing", "draft.json"]))
    let record = BackendArrivalAppChats.Record(owner: .app, sourceId: "drafts/outgoing", relative: "draft.json", identity: identity,
      rawBytes: try .init(0), rawSha256: CloudSyncBytes.hash(Data()), normalizedSha256: CloudSyncBytes.hash(Data()), ranges: [],
      versionId: B6ChatScratch.version, parents: [], originDeviceId: B6ChatScratch.device, modifiedAt: 1, keyEpoch: 1)
    try record.validate()
    XCTAssertTrue(record.archiveOnly)
    XCTAssertEqual(record.kind, "app-chats")
  }
}

private struct B6ChatScratch: Sendable {
  static let subject = "synthetic-b6-account"
  static let subjectHash = CloudSyncBytes.hash(Data(subject.utf8))
  static let device = "60000000-0000-4000-8000-000000000006"
  static let version = "60000000-0000-4000-8000-000000000016"
  static let parent = "60000000-0000-4000-8000-000000000026"
  let root: URL
  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-b6-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }
  func remove() { try? FileManager.default.removeItem(at: root) }
  func account(_ name: String) -> URL { root.appendingPathComponent("cloud/" + Self.subjectHash + "/" + name) }
  func write(_ bytes: Data, relative: String) throws -> URL {
    let file = root.appendingPathComponent(relative)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try bytes.write(to: file)
    return file
  }
  func archive(_ content: B6ChatContent) throws -> BackendCloudConversationArchive {
    try .init(directory: account("archive"), content: content, subjectHash: Self.subjectHash)
  }
  func exportAll(content: B6ChatContent, chunkBytes: Int = 1024) async throws -> (operations: [CloudOperation], files: [CloudLocalBlob]) {
    let chunks = try BackendCloudConversationChunks(directory: account("chunks"), content: content, subjectHash: Self.subjectHash)
    let journal = try BackendCloudConversationReconciler(directory: account("journal"), subjectHash: Self.subjectHash)
    let root = CloudConversationRoot(sourceID: "native-home", profileID: "inactive", provider: .claude,
      directory: self.root.appendingPathComponent("source"))
    let export = try CloudConversationExport(roots: [root], chunks: chunks, journal: journal, deviceID: Self.device,
      cut: .init(snapshotId: Self.version, at: 1, watermarks: [:]), chunkBytes: chunkBytes)
    var operations: [CloudOperation] = [], files: [CloudLocalBlob] = []
    while let page = try await export.next() { operations += page.operations; files += page.files }
    return (operations, files)
  }
  func transfer(archive: BackendCloudConversationArchive, content: B6ChatContent, chunkBytes: Int = 1024) async throws -> [CloudOperation] {
    let page = try await exportAll(content: content, chunkBytes: chunkBytes)
    let staged = try await archive.prepare(page.operations, files: page.files)
    _ = try await archive.apply(page.operations, staged: staged)
    return page.operations
  }
  func paths() throws -> BackendArrivalPaths {
    try .init(anchors: [.init(identity: PortablePath(anchor: .home), localPath: root.path),
      .init(identity: PortablePath(anchor: .deck), localPath: root.appendingPathComponent("deck").path)],
      inspect: { _ in .missing }, entries: { _ in [] })
  }
  static func original(bytes: Data, stamp: Int64 = 1) throws -> BackendArrivalChats.Original {
    try .init(versionId: version, parents: [parent], originDeviceId: "60000000-0000-4000-8000-000000000036",
      modifiedAt: stamp, keyEpoch: 2, rawSha256: CloudSyncBytes.hash(bytes), byteLength: Int64(bytes.count))
  }
  func providerSource(bytes: Data, original: BackendArrivalChats.Original,
    format: BackendArrivalChatPaths.Format = .opaque) async throws -> BackendArrivalChats.Source {
    _ = try write(bytes, relative: "provider/raw.bin")
    let cursor = try CloudConversationEnumerator(roots: [.init(sourceID: "native-home", profileID: "inactive", provider: .claude,
      directory: root.appendingPathComponent("provider"), relativePrefix: "projects")])
    let found = try await cursor.next()
    let file = try XCTUnwrap(found)
    return try .init(recordId: "native-record", homeId: "native-home", file: file,
      conversationId: "60000000-0000-4000-8000-000000000046", workingDirectory: PortablePath(anchor: .home),
      format: format, layout: format == .claudeJSONL ? "60000000-0000-4000-8000-000000000046.jsonl" : "raw.bin", original: original)
  }
  func capture(_ source: BackendArrivalChats.Source, previous: [BackendArrivalChats.Record] = []) async throws -> BackendArrivalChats.Snapshot {
    try await BackendArrivalChats.capture(previous: previous, by: Self.device, keyEpoch: 9,
      ports: .init(paths: paths(), inventory: { .init(sources: [source], complete: true) }, disposition: { _ in .active },
        store: { _, _, raw, offset, length, hash in try Self.slice(raw, offset: offset, length: length, hash: hash) }))
  }
  static func slice(_ raw: BackendArrivalChats.Raw, offset: Int64, length: Int, hash: String) throws -> ArrivalSlice {
    let digest = try BackendArrivalChatPaths.digest(length: Int64(length), read: { try raw.read(offset + $0, $1) })
    guard digest.sha256 == hash, try raw.unchanged() else { throw BackendArrivalChats.Failure.changedSource }
    return .init(bundleId: "60000000-0000-4000-8000-000000000056", partNumber: 1,
      offset: try .init(0), length: try .init(Int64(length)), sha256: hash)
  }
}

/// Only the fixture content codec is synthetic; archive, export, filesystem and writer are real.
private actor B6ChatContent: CloudContentPort {
  var epoch = 1
  func setEpoch(_ value: Int) { epoch = value }
  func state(storageClass: CloudStorageClass) -> CloudContentState { .init(available: true, epoch: epoch, reason: nil) }
  func seal(_ bytes: Data, blobId: String, storageClass: CloudStorageClass, purpose: CloudPurpose, epoch: Int,
    codec: CloudContentCodec) throws -> CloudContentEnvelope {
    .init(v: 1, suite: "b6-fixture", storageClass: storageClass, purpose: purpose, epoch: epoch, blobId: blobId,
      codec: .identity, plainBytes: Int64(bytes.count), nonce: "fixture", ciphertext: bytes.base64EncodedString(), tag: "fixture")
  }
  func open(_ envelope: CloudContentEnvelope) throws -> Data {
    guard envelope.suite == "b6-fixture", let bytes = Data(base64Encoded: envelope.ciphertext),
      bytes.count == envelope.plainBytes else { throw CloudFailure.checksumMismatch }
    return bytes
  }
}
