import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// g18: original app/Hoot/flow/knowledge custody. Source-only declarations for the later joined proof.
/// Every chat, file, account, device and key below is synthetic and lives in a temporary folder.
final class ArrivalG18Tests: XCTestCase, @unchecked Sendable {
  typealias Owner = BackendCloudBrainAppChats.ArrivalCaptureOwner
  typealias Failure = BackendCloudBrainAppChats.ArrivalFailure

  // MARK: Original links survive capture

  func testAppHootKnowledgeMediaProjectAndSessionLinksSurviveCapture() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    try f.writeFullAccount()
    let owner = try await f.bind()
    let ports = try await owner.ports(retain: f.retain)
    let cut = try await ports.inventory()
    XCTAssertEqual(cut.enumerated, f.roots.sourceIds)
    XCTAssertTrue(cut.complete)
    let snapshot = try await BackendArrivalAppChats.capture(previous: [], by: G18Fixture.device, keyEpoch: 1, ports: ports)
    XCTAssertTrue(snapshot.complete)
    XCTAssertTrue(snapshot.waiting.isEmpty)
    let byId = Dictionary(uniqueKeysWithValues: snapshot.records.map { ($0.identity.recordId, $0) })
    for (_, identity) in f.registry.all() {
      let record = try XCTUnwrap(byId[identity.recordId], identity.recordId)
      XCTAssertEqual(record.identity, identity, "registry identity, links, row and project survive unchanged")
    }
    let chat = try XCTUnwrap(byId["chat-s1"])
    XCTAssertEqual(chat.identity.links, ["provider-conversation-1"])
    XCTAssertEqual(chat.identity.row?.name, "Synthetic chat")
    XCTAssertEqual(chat.identity.projectId, "proj")
    let entry = try chat.entry()
    XCTAssertEqual(entry.payload.raw["links"].elements?.compactMap(\.string), ["provider-conversation-1"])
    XCTAssertEqual(entry.payload.raw["projectId"].string, "proj")
    let media = try XCTUnwrap(byId["media-s1-picture"])
    XCTAssertEqual(media.identity.parentId, "chat-s1")
    XCTAssertEqual(media.rawSha256, CloudSyncBytes.hash(G18Fixture.picture), "media bytes are the original bytes")
    XCTAssertEqual(try XCTUnwrap(byId["knowledge-asset"]).identity.file.anchor, .project)
    XCTAssertEqual(try XCTUnwrap(byId["knowledge-asset"]).kind, "memory")
    XCTAssertEqual(try XCTUnwrap(byId["hoot-chat"]).kind, "app-chats")
    XCTAssertEqual(try XCTUnwrap(byId["provider-memory"]).inventoryRow, "I07")
    // Every non-empty file reached the keeper once, through the same pinned original.
    let kept = await f.keeper.retainedIds()
    XCTAssertEqual(Set(kept), Set(f.registry.all().map { $0.1.recordId }))
  }

  func testImportedOriginalKeepsAuthenticIdParentsAuthorAndStamp() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    try f.writeFullAccount()
    let bytes = try Data(contentsOf: f.sessionChat)
    let parent = "18000000-0000-4000-8000-0000000000a1", author = "18000000-0000-4000-8000-0000000000b2"
    let imported = try BackendArrivalChats.Original(versionId: "18000000-0000-4000-8000-0000000000c3", parents: [parent],
      originDeviceId: author, modifiedAt: 1_600_000_000_000, keyEpoch: 1, rawSha256: CloudSyncBytes.hash(bytes),
      byteLength: Int64(bytes.count))
    await f.originals.preseed("chat-s1", imported)
    let owner = try await f.bind()
    let ports = try await owner.ports(retain: f.retain)
    let snapshot = try await BackendArrivalAppChats.capture(previous: [], by: G18Fixture.device, keyEpoch: 1, ports: ports)
    let record = try XCTUnwrap(snapshot.records.first { $0.identity.recordId == "chat-s1" })
    XCTAssertEqual(record.versionId, imported.versionId)
    XCTAssertEqual(record.parents, [parent])
    XCTAssertEqual(record.originDeviceId, author, "an imported original keeps its author, not this device")
    XCTAssertEqual(record.modifiedAt, 1_600_000_000_000, "an imported original keeps its stamp, not this clock")
    // A genuinely new local file is admitted once: a second cut reuses the same durable revision.
    let first = try XCTUnwrap(snapshot.records.first { $0.identity.recordId == "hoot-chat" })
    let again = try await BackendArrivalAppChats.capture(previous: [], by: G18Fixture.device, keyEpoch: 1, ports: ports)
    XCTAssertEqual(again.records.first { $0.identity.recordId == "hoot-chat" }?.versionId, first.versionId)
    let admissions = await f.originals.admissions
    XCTAssertEqual(admissions["hoot-chat"], 1)
  }

  // MARK: Provider knowledge (I07) registration

  func testProviderKnowledgeRootsAreRegisteredAndAMissingSupplierRefuses() throws {
    let f = try G18Fixture()
    defer { f.remove() }
    XCTAssertTrue(f.roots.sourceIds.contains("provider-knowledge"))
    XCTAssertEqual(f.roots.roots.first { $0.source.sourceId == "provider-knowledge" }?.owner, .providerKnowledge)
    XCTAssertThrowsError(try f.makeRoots(providerKnowledge: nil)) { XCTAssertEqual($0 as? Failure, .knowledgeUnavailable) }
    // An explicit empty supplier is a registered zero, not a missing one.
    let empty = try f.makeRoots(providerKnowledge: [])
    XCTAssertFalse(empty.sourceIds.contains("provider-knowledge"))
    XCTAssertTrue(empty.sourceIds.isSuperset(of: ["session-chats", "hoot-chat", "flow", "hoot", "knowledge"]))
    // A supplier cannot smuggle an app/Hoot owner in as provider knowledge.
    let wrong = BackendArrivalAppChats.Root(owner: .app, source: f.providerSource, identify: { _ in throw Failure.invalidBinding })
    XCTAssertThrowsError(try f.makeRoots(providerKnowledge: [wrong])) { XCTAssertEqual($0 as? Failure, .invalidBinding) }
    // Two suppliers for one source id are ambiguous ownership.
    let twice = BackendArrivalAppChats.Root(owner: .providerKnowledge, source: f.providerSource, identify: { _ in throw Failure.invalidBinding })
    XCTAssertThrowsError(try f.makeRoots(providerKnowledge: [twice, twice])) { XCTAssertEqual($0 as? Failure, .invalidBinding) }
  }

  func testDuplicateProjectRegistrationRefusesBinding() throws {
    let f = try G18Fixture()
    defer { f.remove() }
    let project = BackendCloudBrainProjectRoot(projectId: "proj", rootId: "root", path: f.project)
    XCTAssertThrowsError(try BackendCloudBrainFlow.arrivalRoots(dataRoot: f.data, hootRoot: f.hoot, projects: [project, project],
      resolveProject: { _, _ in nil }, identify: { _, _, _ in throw Failure.invalidBinding })) {
      XCTAssertEqual($0 as? Failure, .invalidBinding)
    }
  }

  func testKnowledgeIdentityForAnotherProjectBlocksCompleteness() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    try f.writeFullAccount()
    f.registry.set(.knowledge, "knowledge", f.knowledgeKey + "/notes.md", try BackendArrivalAppChats.Identity(
      recordId: "knowledge-notes", conversationId: "knowledge-notes", kind: .spec,
      file: PortablePath(anchor: .project, projectId: "other", rootId: "root", segments: ["notes.md"]),
      projectId: "other", rootId: "root"))
    let owner = try await f.bind()
    let ports = try await owner.ports(retain: f.retain)
    await f.assertFails(.incompleteInventory) { _ = try await ports.inventory() }
    let kept = await f.keeper.retainedIds()
    XCTAssertTrue(kept.isEmpty, "an incomplete cut retains nothing and publishes no facts")
    await f.assertFails(.incompleteInventory) { _ = try await owner.arrivalEvidence() }
  }

  // MARK: No chat-age cutoff, no reconstructed message loss

  func testOldRawFilesAreRetainedWithoutAgeCutoffAsExactBytes() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    try f.writeFullAccount()
    let ancient = Date(timeIntervalSince1970: 86_400 * 400)
    for file in [f.sessionChat, f.hootArchive] {
      try FileManager.default.setAttributes([.modificationDate: ancient], ofItemAtPath: file.path)
    }
    let owner = try await f.bind()
    let ports = try await owner.ports(retain: f.retain)
    let snapshot = try await BackendArrivalAppChats.capture(previous: [], by: G18Fixture.device, keyEpoch: 1, ports: ports)
    let archive = try XCTUnwrap(snapshot.records.first { $0.identity.recordId == "hoot-archive-old" })
    XCTAssertEqual(archive.rawSha256, CloudSyncBytes.hash(try Data(contentsOf: f.hootArchive)), "raw file bytes, not display messages")
    let chat = try XCTUnwrap(snapshot.records.first { $0.identity.recordId == "chat-s1" })
    XCTAssertEqual(chat.rawSha256, CloudSyncBytes.hash(try Data(contentsOf: f.sessionChat)))
    let pinned = await f.retainer.pinnedHashes()
    XCTAssertEqual(pinned["hoot-archive-old"], archive.rawSha256)
    XCTAssertEqual(pinned["chat-s1"], chat.rawSha256)
  }

  func testHootArchivesAreNeverPrunedByCountOrAge() throws {
    let f = try G18Fixture()
    defer { f.remove() }
    let count = BackendHootChatStore.keptArchives + 5
    for index in 0..<count {
      let file = f.hoot.appendingPathComponent("chat-archive-synthetic-\(index).json")
      try Data("{\"n\":\(index)}".utf8).write(to: file)
      try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index))], ofItemAtPath: file.path)
    }
    BackendHootChatStore.pruneArchives(in: f.hoot)
    let left = try FileManager.default.contentsOfDirectory(atPath: f.hoot.path).filter { $0.hasPrefix("chat-archive-") }
    XCTAssertEqual(left.count, count)
  }

  func testPreMediaOriginalsAreDeclaredForAppAndHoot() throws {
    let f = try G18Fixture()
    defer { f.remove() }
    let sources = Dictionary(uniqueKeysWithValues: BackendCloudBrainAppChats.sources(dataRoot: f.data, hootRoot: f.hoot).map { ($0.sourceId, $0) })
    XCTAssertTrue(sources["hoot-chat"]?.included("chat.json.pre-media") == true)
    XCTAssertTrue(sources["session-chats"]?.included("s1/chat.json.pre-media") == true)
    XCTAssertTrue(sources["session-chats"]?.included("s1/new-engine/chat.json.pre-media") == true)
  }

  // MARK: Failed versus true zero

  func testTrueZeroAccountPublishesExplicitCompleteZeroFacts() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    let owner = try await f.bind()
    let ports = try await owner.ports(retain: f.retain)
    let cut = try await ports.inventory()
    XCTAssertTrue(cut.complete)
    XCTAssertTrue(cut.sources.isEmpty)
    let facts = try await owner.arrivalEvidence()
    XCTAssertEqual(Set(facts.map(\.sourceId)), f.roots.sourceIds)
    for fact in facts {
      guard case .complete(let items, let bytes, let root) = fact.coverage else { return XCTFail("zero is complete") }
      XCTAssertEqual(items, 0)
      XCTAssertEqual(bytes, 0)
      XCTAssertEqual(root, CloudSyncBytes.hash(try CloudWire.canonical([ArrivalEntry]())))
    }
  }

  func testUnreadableRootIsFailedNeverAnEmptySource() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    let chats = f.data.appendingPathComponent("session-chats")
    try FileManager.default.removeItem(at: chats)
    try Data("not a folder".utf8).write(to: chats)
    let owner = try await f.bind()
    let ports = try await owner.ports(retain: f.retain)
    await f.assertFails(.incompleteInventory) { _ = try await ports.inventory() }
    await f.assertFails(.incompleteInventory) { _ = try await owner.arrivalEvidence() }
  }

  func testEvidenceCountsBytesPerProjectPartition() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    try f.writeFullAccount()
    let owner = try await f.bind()
    let ports = try await owner.ports(retain: f.retain)
    _ = try await ports.inventory()
    let facts = try await owner.arrivalEvidence()
    let knowledge = try XCTUnwrap(facts.first { $0.sourceId == "knowledge" && $0.projectId == "proj" })
    guard case .complete(let items, let bytes, _) = knowledge.coverage else { return XCTFail("knowledge complete") }
    XCTAssertEqual(items, 2)
    XCTAssertEqual(bytes, Int64(G18Fixture.notes.utf8.count + G18Fixture.picture.count))
    XCTAssertEqual(knowledge.kind, "memory")
    XCTAssertEqual(facts.first { $0.sourceId == "hoot-chat" }?.kind, "app-chats")
  }

  // MARK: Wrong original, account and receipt

  func testChangedOriginalLengthRefusesBeforeKeeper() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    try f.writeFullAccount()
    await f.originals.setLengthSkew(1)
    let owner = try await f.bind()
    let ports = try await owner.ports(retain: f.retain)
    await f.assertFails(.changedOriginal) { _ = try await ports.inventory() }
    let kept = await f.keeper.retainedIds()
    XCTAssertTrue(kept.isEmpty)
  }

  func testPinnedOriginalWithAnotherHashIsRefusedBeforeKeeper() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    try f.writeFullAccount()
    await f.retainer.corrupt()
    let owner = try await f.bind()
    let ports = try await owner.ports(retain: f.retain)
    await f.assertFails(.changedOriginal) { _ = try await ports.inventory() }
    let kept = await f.keeper.retainedIds()
    XCTAssertTrue(kept.isEmpty, "a pin that does not match the entry never reaches the raw keeper")
  }

  func testStaleOrForeignSliceReceiptIsRefused() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    try f.writeFullAccount()
    let owner = try await f.bind()
    let ports = try await owner.ports(retain: f.retain)
    let cut = try await ports.inventory()
    let source = try XCTUnwrap(cut.sources.first { $0.identity.recordId == "chat-s1" })
    let raw = try source.open()
    let version = try XCTUnwrap(source.original?.versionId)
    await f.assertFails(.staleCapture) {
      _ = try await ports.store(source, version, raw, 0, Int(raw.length), String(repeating: "0", count: 64))
    }
    await f.assertFails(.staleCapture) {
      _ = try await ports.store(source, "18000000-0000-4000-8000-0000000000ff", raw, 0, Int(raw.length), CloudSyncBytes.hash(try raw.read(0, Int(raw.length))))
    }
    let slice = try await ports.store(source, version, raw, 0, Int(raw.length), CloudSyncBytes.hash(try raw.read(0, Int(raw.length))))
    let stored = await f.slices.count
    XCTAssertEqual(slice.sha256, CloudSyncBytes.hash(try raw.read(0, Int(raw.length))))
    let after = await f.slices.count
    XCTAssertEqual(after, stored, "a replay reuses the durable slice; nothing is resealed")
  }

  func testAnotherAccountCannotReachThisOwner() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    _ = try await f.bind()
    let other = CloudArrivalWriteLifetime()
    await f.assertFails(.ownerUnavailable) { _ = try await f.hootStore.arrivalCaptureOwner(subject: "another-synthetic-account", lifetime: f.lifetime) }
    await f.assertFails(.ownerUnavailable) { _ = try await f.hootStore.arrivalCaptureOwner(subject: G18Fixture.subject, lifetime: other) }
    await f.assertFails(.ownerUnavailable) { _ = try await f.hootStore.arrivalObserveRawChanges(subject: "another-synthetic-account", lifetime: f.lifetime) }
    // Unbinding with another account leaves this account's owner in place.
    await f.hootStore.arrivalUnbindCapture(subject: "another-synthetic-account", lifetime: other)
    _ = try await f.hootStore.arrivalCaptureOwner(subject: G18Fixture.subject, lifetime: f.lifetime)
    // A second binding for the same store is refused: one owner only.
    await f.assertFails(.invalidBinding) { try await f.hootStore.arrivalBindCapture(f.owners(), authority: f.authority) }
  }

  // MARK: Off, absent and inert

  func testUnboundOrUnmatchedOwnerIsInertAndBindingDoesNoIO() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    await f.assertFails(.ownerUnavailable) { _ = try await f.hootStore.arrivalCaptureOwner(subject: G18Fixture.subject, lifetime: f.lifetime) }
    // Binding against folders that do not exist creates nothing and reads nothing.
    let away = f.root.appendingPathComponent("never-created", isDirectory: true)
    let roots = try BackendCloudBrainAppChats.arrivalRoots(dataRoot: away, hootRoot: f.hoot, projects: [], providerKnowledge: [],
      resolveProject: { _, _ in nil }, identify: { _, _, _ in throw Failure.invalidBinding })
    try await f.hootStore.arrivalBindCapture(f.owners(roots: roots), authority: f.authority)
    XCTAssertFalse(FileManager.default.fileExists(atPath: away.path))
    let calls = await f.originals.calls
    XCTAssertEqual(calls, 0)
    // A root for another Hoot folder cannot bind to this store.
    let g = try G18Fixture()
    defer { g.remove() }
    await g.assertFails(.invalidBinding) { try await g.hootStore.arrivalBindCapture(g.owners(roots: roots), authority: g.authority) }
  }

  func testZeroBrainEpochNeverCaptures() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    try f.writeFullAccount()
    try await f.hootStore.arrivalBindCapture(f.owners(brainEpoch: 0), authority: f.authority)
    let owner = try await f.hootStore.arrivalCaptureOwner(subject: G18Fixture.subject, lifetime: f.lifetime)
    let ports = try await owner.ports(retain: f.retain)
    await f.assertFails(.invalidBinding) { _ = try await ports.inventory() }
    let calls = await f.originals.calls
    XCTAssertEqual(calls, 0)
  }

  // MARK: Cancellation, drain and subscriptions

  func testAttachmentDetachAtFinalCommitCancelsAndDrains() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    try f.writeFullAccount()
    let owner = try await f.bind()
    let gate = G18Gate()
    await f.retainer.setGate(gate)
    let ports = try await owner.ports(retain: f.retain)
    let capture = Task { try await ports.inventory() }
    await gate.waitUntilEntered()
    // While the capture is in flight a second capture or a re-bind is busy, never a parallel writer.
    await f.assertFails(.busy) { _ = try await ports.inventory() }
    await f.assertFails(.busy) { _ = try await owner.ports(retain: f.retain) }
    let detach = Task { await f.hootStore.arrivalUnbindCapture(subject: G18Fixture.subject, lifetime: f.lifetime) }
    await gate.release()
    await detach.value
    do { _ = try await capture.value; XCTFail("detach cancels the capture") } catch {}
    let kept = await f.keeper.retainedIds()
    XCTAssertTrue(kept.isEmpty, "a pin returning after detach never reaches the keeper")
    await f.assertFails(.ownerUnavailable) { _ = try await f.hootStore.arrivalCaptureOwner(subject: G18Fixture.subject, lifetime: f.lifetime) }
    do { _ = try await owner.arrivalEvidence(); XCTFail("a stopped owner has no evidence") } catch {}
    XCTAssertTrue(f.lifetime.isActive, "detach stops this attachment only, never the account")
  }

  func testAccountRevocationCancelsCaptureAndLeavesAnotherAccountWorking() async throws {
    let a = try G18Fixture(), b = try G18Fixture()
    defer { a.remove(); b.remove() }
    try a.writeFullAccount()
    try b.writeFullAccount()
    let ownerA = try await a.bind(), ownerB = try await b.bind()
    let gate = G18Gate()
    await a.originals.setGate(gate)
    let portsA = try await ownerA.ports(retain: a.retain)
    let capture = Task { try await portsA.inventory() }
    await gate.waitUntilEntered()
    a.lifetime.invalidate()
    await gate.release()
    do { _ = try await capture.value; XCTFail("a revoked account cannot finish its capture") } catch {}
    let keptA = await a.keeper.retainedIds()
    XCTAssertTrue(keptA.isEmpty)
    let portsB = try await ownerB.ports(retain: b.retain)
    let cutB = try await portsB.inventory()
    XCTAssertTrue(cutB.complete)
    let keptB = await b.keeper.retainedIds()
    XCTAssertFalse(keptB.isEmpty)
  }

  func testRawObservationIsOwnedAndFinishesOnDetach() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    _ = try await f.bind()
    let observation = try await f.hootStore.arrivalObserveRawChanges(subject: G18Fixture.subject, lifetime: f.lifetime)
    let drained = Task { var n = 0; for await _ in observation.events { n += 1 }; return n }
    await f.hootStore.arrivalUnbindCapture(subject: G18Fixture.subject, lifetime: f.lifetime)
    _ = await drained.value
    // After detach no new observation can be opened on the stopped owner.
    await f.assertFails(.ownerUnavailable) { _ = try await f.hootStore.arrivalObserveRawChanges(subject: G18Fixture.subject, lifetime: f.lifetime) }
  }

  // MARK: Authority and Bin

  func testCaptureNeverReachesBinOrManualAccess() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    try f.writeFullAccount()
    let owner = try await f.bind()
    let ports = try await owner.ports(retain: f.retain)
    _ = try await BackendArrivalAppChats.capture(previous: [], by: G18Fixture.device, keyEpoch: 1, ports: ports)
    let reach = await f.keeper.reach()
    XCTAssertEqual(reach.bin, 0)
    XCTAssertEqual(reach.manual, 0)
    XCTAssertEqual(reach.legacyMutations, 0)
  }

  func testWithheldAndKeepPublishedMarksAreConsultedBeforeReading() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    try f.writeFullAccount()
    await f.marks.set("chat-s1", .withheld)
    await f.marks.set("hoot-chat", .keepPublished)
    let owner = try await f.bind()
    let ports = try await owner.ports(retain: f.retain)
    let cut = try await ports.inventory()
    XCTAssertFalse(cut.sources.contains { $0.identity.recordId == "chat-s1" })
    XCTAssertFalse(cut.sources.contains { $0.identity.recordId == "hoot-chat" })
    let asked = await f.originals.asked
    XCTAssertFalse(asked.contains("chat-s1"), "a withheld file is never read for admission or pinned")
    XCTAssertFalse(asked.contains("hoot-chat"))
    let kept = await f.keeper.retainedIds()
    XCTAssertFalse(kept.contains("chat-s1"))
  }

  func testPreviousRecordFromAnotherOwnerRefuses() async throws {
    let f = try G18Fixture()
    defer { f.remove() }
    try f.writeFullAccount()
    let owner = try await f.bind()
    let ports = try await owner.ports(retain: f.retain)
    let snapshot = try await BackendArrivalAppChats.capture(previous: [], by: G18Fixture.device, keyEpoch: 1, ports: ports)
    let chat = try XCTUnwrap(snapshot.records.first { $0.identity.recordId == "chat-s1" })
    let moved = BackendArrivalAppChats.Record(owner: .hoot, sourceId: chat.sourceId, relative: chat.relative, identity: chat.identity,
      rawBytes: chat.rawBytes, rawSha256: chat.rawSha256, normalizedSha256: chat.normalizedSha256, ranges: chat.ranges,
      versionId: chat.versionId, parents: chat.parents, originDeviceId: chat.originDeviceId, modifiedAt: chat.modifiedAt,
      keyEpoch: chat.keyEpoch, original: chat.original)
    await f.previous.set([moved])
    await f.assertFails(.invalidBinding) { _ = try await ports.inventory() }
  }
}

// MARK: - Synthetic owners

private struct G18Fixture: Sendable {
  static let subject = "synthetic-g18-account"
  static let device = "18000000-0000-4000-8000-000000000018"
  static let picture = Data([0x89, 0x50, 0x4e, 0x47, 0, 1, 2, 3, 4, 5, 6, 7])
  static let notes = "# Synthetic notes\nNothing real.\n"
  let root: URL
  let data: URL
  let hoot: URL
  let project: URL
  let providerFolder: URL
  let knowledgeKey: String
  let registry = G18Registry()
  let originals = G18Originals()
  let retainer = G18Retainer()
  let keeper = G18Keeper()
  let slices = G18Slices()
  let marks = G18Marks()
  let previous = G18Previous()
  let lifetime = CloudArrivalWriteLifetime()
  let authority: BackendArrivalW4AI.Authority
  let hootStore: BackendHootChatStore
  let roots: BackendCloudBrainAppChats.ArrivalRoots

  var sessionChat: URL { data.appendingPathComponent("session-chats/s1/chat.json") }
  var hootArchive: URL { hoot.appendingPathComponent("chat-archive-old.json") }
  var providerSource: BackendCloudBrainFilesSource {
    .init(sourceId: "provider-knowledge", root: providerFolder, include: ["**"], projection: .createOnly(transform: nil))
  }

  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g18-" + UUID().uuidString, isDirectory: true)
    data = root.appendingPathComponent("data", isDirectory: true)
    hoot = root.appendingPathComponent("hoot", isDirectory: true)
    project = root.appendingPathComponent("project", isDirectory: true)
    providerFolder = root.appendingPathComponent("provider-knowledge", isDirectory: true)
    for folder in [data, hoot, project, providerFolder, data.appendingPathComponent("session-chats", isDirectory: true)] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let real = (try? BackendKnowledgeFormat.realProject(project.path)) ?? project.resolvingSymlinksInPath().path
    knowledgeKey = BackendKnowledgeFormat.projectKey(real)
    let lifetime = self.lifetime
    authority = BackendArrivalW4AI.Authority(subject: Self.subject, deviceId: Self.device, lifetime: lifetime, check: {})
    hootStore = try BackendHootChatStore(file: hoot.appendingPathComponent("chat.json"))
    roots = try Self.roots(data: data, hoot: hoot, project: project, registry: registry,
      providerKnowledge: [Self.providerRoot(folder: providerFolder, registry: registry)])
  }

  func remove() { try? FileManager.default.removeItem(at: root) }

  /// The injected G05 range port (the public factory binds the Engine's one BackendArrivalOriginalContent instead).
  var retain: @Sendable (ArrivalEntry, BackendArrivalChats.Raw) async throws -> ArrivalPinnedRangeStage.Original {
    let retainer = self.retainer
    return { entry, raw in try await retainer.retain(entry, raw) }
  }

  static func providerRoot(folder: URL, registry: G18Registry) -> BackendArrivalAppChats.Root {
    .init(owner: .providerKnowledge, source: .init(sourceId: "provider-knowledge", root: folder, include: ["**"],
      projection: .createOnly(transform: nil)), identify: { try registry.identity(.providerKnowledge, "provider-knowledge", $0) })
  }

  static func roots(data: URL, hoot: URL, project: URL, registry: G18Registry,
    providerKnowledge: [BackendArrivalAppChats.Root]?) throws -> BackendCloudBrainAppChats.ArrivalRoots {
    try BackendCloudBrainAppChats.arrivalRoots(dataRoot: data, hootRoot: hoot,
      projects: [.init(projectId: "proj", rootId: "root", path: project)], providerKnowledge: providerKnowledge,
      resolveProject: { _, _ in project }, identify: { owner, source, relative in try registry.identity(owner, source, relative) })
  }

  func makeRoots(providerKnowledge: [BackendArrivalAppChats.Root]?) throws -> BackendCloudBrainAppChats.ArrivalRoots {
    try Self.roots(data: data, hoot: hoot, project: project, registry: registry, providerKnowledge: providerKnowledge)
  }

  func owners(roots: BackendCloudBrainAppChats.ArrivalRoots? = nil, brainEpoch: Int = 1) throws -> BackendCloudBrainAppChats.ArrivalCaptureOwners {
    let deck = root.appendingPathComponent("deck", isDirectory: true)
    let paths = try BackendArrivalPaths(anchors: [
      .init(identity: PortablePath(anchor: .home), localPath: root.path),
      .init(identity: PortablePath(anchor: .deck), localPath: deck.path),
      .init(identity: PortablePath(anchor: .project, projectId: "proj", rootId: "root"), localPath: project.path)
    ], inspect: { _ in .missing }, entries: { _ in [] })
    let originals = self.originals, slices = self.slices, marks = self.marks, previous = self.previous
    return .init(roots: roots ?? self.roots, paths: paths, brainEpoch: brainEpoch,
      previous: { await previous.records() },
      original: { try await originals.original($0) },
      disposition: { await marks.disposition($0) },
      store: { source, version, raw, offset, length, hash in
        try await slices.store(recordId: source.identity.recordId, version: version, raw: raw, offset: offset, length: length, hash: hash)
      }, keeper: keeper)
  }

  func bind() async throws -> BackendCloudBrainAppChats.ArrivalCaptureOwner {
    try await hootStore.arrivalBindCapture(owners(), authority: authority)
    return try await hootStore.arrivalCaptureOwner(subject: Self.subject, lifetime: lifetime)
  }

  func write(_ bytes: Data, _ file: URL) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try bytes.write(to: file)
  }

  /// Synthetic app chat + media, Hoot chat + archive, flow, Hoot knowledge, project knowledge + asset, provider memory.
  func writeFullAccount() throws {
    let deck = { (parts: [String]) in try PortablePath(anchor: .deck, segments: parts) }
    try write(Data("{\"messages\":[{\"role\":\"user\",\"text\":\"synthetic\"}],\"busy\":true}".utf8), sessionChat)
    registry.set(.app, "session-chats", "s1/chat.json", try .init(recordId: "chat-s1", conversationId: "s1", kind: .chat,
      file: deck(["session-chats", "s1", "chat.json"]), projectId: "proj", rootId: "root", links: ["provider-conversation-1"],
      row: .init(id: "s1", name: "Synthetic chat", type: .chat, projectId: "proj")))
    try write(Self.picture, data.appendingPathComponent("session-chats/s1/media/picture.png"))
    registry.set(.app, "session-chats", "s1/media/picture.png", try .init(recordId: "media-s1-picture", conversationId: "s1",
      kind: .attachment, file: deck(["session-chats", "s1", "media", "picture.png"]), parentId: "chat-s1", projectId: "proj", rootId: "root"))
    try write(Data("{\"version\":1,\"provider\":\"claude\",\"conversationId\":\"hoot-c1\",\"events\":[]}".utf8), hoot.appendingPathComponent("chat.json"))
    registry.set(.hoot, "hoot-chat", "chat.json", try .init(recordId: "hoot-chat", conversationId: "hoot-c1", kind: .hoot,
      file: deck(["hoot", "chat.json"])))
    try write(Data("{\"version\":1,\"conversationId\":\"hoot-c0\",\"events\":[]}".utf8), hootArchive)
    registry.set(.hoot, "hoot-chat", "chat-archive-old.json", try .init(recordId: "hoot-archive-old", conversationId: "hoot-c0",
      kind: .hoot, file: deck(["hoot", "chat-archive-old.json"]), parentId: "hoot-chat"))
    try write(Data("synthetic hoot memory\n".utf8), hoot.appendingPathComponent("memory/notes.md"))
    registry.set(.hootKnowledge, "hoot", "memory/notes.md", try .init(recordId: "hoot-memory", conversationId: "hoot-memory",
      kind: .spec, file: deck(["hoot", "memory", "notes.md"])))
    try write(Data("{\"step\":1}\n".utf8), data.appendingPathComponent("deck-memory/job-flow.jsonl"))
    registry.set(.flow, "flow", "job-flow.jsonl", try .init(recordId: "flow-log", conversationId: "flow-log", kind: .spec,
      file: deck(["deck-memory", "job-flow.jsonl"])))
    let knowledge = data.appendingPathComponent("knowledge/" + knowledgeKey, isDirectory: true)
    try write(Data(Self.notes.utf8), knowledge.appendingPathComponent("notes.md"))
    registry.set(.knowledge, "knowledge", knowledgeKey + "/notes.md", try .init(recordId: "knowledge-notes", conversationId: "knowledge-notes",
      kind: .spec, file: PortablePath(anchor: .project, projectId: "proj", rootId: "root", segments: ["notes.md"]),
      projectId: "proj", rootId: "root"))
    try write(Self.picture, knowledge.appendingPathComponent("assets/diagram.png"))
    registry.set(.knowledge, "knowledge", knowledgeKey + "/assets/diagram.png", try .init(recordId: "knowledge-asset", conversationId: "knowledge-notes",
      kind: .screenshot, file: PortablePath(anchor: .project, projectId: "proj", rootId: "root", segments: ["assets", "diagram.png"]),
      parentId: "knowledge-notes", projectId: "proj", rootId: "root"))
    try write(Data("synthetic provider memory\n".utf8), providerFolder.appendingPathComponent("memory.md"))
    registry.set(.providerKnowledge, "provider-knowledge", "memory.md", try .init(recordId: "provider-memory", conversationId: "provider-memory",
      kind: .spec, file: PortablePath(anchor: .home, segments: ["provider-knowledge", "memory.md"])))
  }

  func assertFails(_ expected: BackendCloudBrainAppChats.ArrivalFailure, file: StaticString = #filePath, line: UInt = #line,
    _ operation: () async throws -> Void) async {
    do {
      try await operation()
      XCTFail("expected \(expected)", file: file, line: line)
    } catch {
      XCTAssertEqual(error as? BackendCloudBrainAppChats.ArrivalFailure, expected, "\(error)", file: file, line: line)
    }
  }
}

/// Stand-in for the session/project/media registry: identities come from registered rows, never from a path hash.
private final class G18Registry: @unchecked Sendable {
  private let lock = NSLock()
  private var rows: [String: BackendArrivalAppChats.Identity] = [:]
  func set(_ owner: BackendArrivalAppChats.Owner, _ source: String, _ relative: String, _ identity: BackendArrivalAppChats.Identity) {
    lock.lock(); defer { lock.unlock() }
    rows[owner.rawValue + "\0" + source + "\0" + relative] = identity
  }
  func identity(_ owner: BackendArrivalAppChats.Owner, _ source: String, _ relative: String) throws -> BackendArrivalAppChats.Identity {
    lock.lock(); defer { lock.unlock() }
    guard let row = rows[owner.rawValue + "\0" + source + "\0" + relative] else { throw BackendCloudBrainAppChats.ArrivalFailure.ownerUnavailable }
    return row
  }
  func all() -> [(String, BackendArrivalAppChats.Identity)] {
    lock.lock(); defer { lock.unlock() }
    return rows.map { ($0.key, $0.value) }
  }
}

/// Owner admission double: a genuinely new local original is admitted once and persisted; an imported one is returned unchanged.
private actor G18Originals {
  private var admitted: [String: BackendArrivalChats.Original] = [:]
  private(set) var admissions: [String: Int] = [:]
  private(set) var calls = 0
  private(set) var asked: [String] = []
  private var skew: Int64 = 0
  private var gate: G18Gate?
  func preseed(_ id: String, _ original: BackendArrivalChats.Original) { admitted[id] = original }
  func setLengthSkew(_ value: Int64) { skew = value }
  func setGate(_ gate: G18Gate) { self.gate = gate }
  func original(_ source: BackendArrivalAppChats.Source) async throws -> BackendArrivalChats.Original {
    calls += 1
    asked.append(source.identity.recordId)
    if let gate { self.gate = nil; await gate.enter() }
    let raw = try source.open()
    let bytes = try raw.read(0, Int(raw.length))
    let hash = CloudSyncBytes.hash(bytes)
    if let known = admitted[source.identity.recordId], known.rawSha256 == hash { return try adjusted(known) }
    let parents = admitted[source.identity.recordId].map { [$0.versionId] } ?? []
    let fresh = try BackendArrivalChats.Original(versionId: UUID().uuidString.lowercased(), parents: parents,
      originDeviceId: G18Fixture.device, modifiedAt: source.modifiedAt, keyEpoch: 1, rawSha256: hash, byteLength: raw.length)
    admitted[source.identity.recordId] = fresh
    admissions[source.identity.recordId, default: 0] += 1
    return try adjusted(fresh)
  }
  private func adjusted(_ original: BackendArrivalChats.Original) throws -> BackendArrivalChats.Original {
    guard skew != 0 else { return original }
    return try .init(versionId: original.versionId, parents: original.parents, originDeviceId: original.originDeviceId,
      modifiedAt: original.modifiedAt, keyEpoch: original.keyEpoch, rawSha256: original.rawSha256, byteLength: original.byteLength + skew)
  }
}

/// G05 range-adapter double: it reads the raw handle itself and hashes independently.
private actor G18Retainer {
  private var pinned: [String: String] = [:]
  private var wrong = false
  private var gate: G18Gate?
  func corrupt() { wrong = true }
  func setGate(_ gate: G18Gate) { self.gate = gate }
  func pinnedHashes() -> [String: String] { pinned }
  nonisolated func retain(_ entry: ArrivalEntry, _ raw: BackendArrivalChats.Raw) async throws -> ArrivalPinnedRangeStage.Original {
    try await pin(entry, raw)
  }
  private func pin(_ entry: ArrivalEntry, _ raw: BackendArrivalChats.Raw) async throws -> ArrivalPinnedRangeStage.Original {
    if let gate { self.gate = nil; await gate.enter() }
    var bytes = Data()
    while Int64(bytes.count) < raw.length {
      let next = try raw.read(Int64(bytes.count), Int(raw.length) - bytes.count)
      guard !next.isEmpty else { break }
      bytes.append(next)
    }
    let hash = wrong ? CloudSyncBytes.hash(bytes + Data([0])) : CloudSyncBytes.hash(bytes)
    pinned[entry.recordId] = hash
    return .init(sourceId: entry.recordId, originalId: entry.versionId, rawBytes: Int64(bytes.count), rawSha256: hash,
      storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
  }
}

/// Durable slice double: hashes each range itself and reuses one reference per (record, version, offset, hash).
private actor G18Slices {
  private var stored: [String: ArrivalSlice] = [:]
  var count: Int { stored.count }
  func store(recordId: String, version: String, raw: BackendArrivalChats.Raw, offset: Int64, length: Int, hash: String) throws -> ArrivalSlice {
    let bytes = try raw.read(offset, length)
    let own = CloudSyncBytes.hash(bytes)
    guard bytes.count == length, own == hash else { throw BackendCloudBrainAppChats.ArrivalFailure.changedOriginal }
    let key = [recordId, version, String(offset), own].joined(separator: "\0")
    if let known = stored[key] { return known }
    let slice = ArrivalSlice(bundleId: UUID().uuidString.lowercased(), partNumber: 1, offset: try ArrivalCounter(0),
      length: try ArrivalCounter(Int64(length)), sha256: own)
    stored[key] = slice
    return slice
  }
}

private actor G18Marks {
  private var values: [String: BackendArrivalChats.CaptureDisposition] = [:]
  func set(_ id: String, _ value: BackendArrivalChats.CaptureDisposition) { values[id] = value }
  func disposition(_ id: String) -> BackendArrivalChats.CaptureDisposition { values[id] ?? .active }
}

private actor G18Previous {
  private var values: [BackendArrivalAppChats.Record] = []
  func set(_ records: [BackendArrivalAppChats.Record]) { values = records }
  func records() -> [BackendArrivalAppChats.Record] { values }
}

/// Raw-keeper double for G21. Its Bin, manual and legacy delete routes count any reach and refuse.
private actor G18Keeper: BackendArrivalRawChatKeeping {
  private var retained: [String] = []
  private var binReads = 0, manualReads = 0, legacy = 0
  func retainedIds() -> [String] { retained }
  func reach() -> (bin: Int, manual: Int, legacyMutations: Int) { (binReads, manualReads, legacy) }
  func retainOriginal(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) throws {
    guard original.sourceId == entry.recordId, original.originalId == entry.versionId,
      original.rawSha256 == entry.rawSha256, original.rawBytes == entry.rawBytes.value else {
      throw BackendCloudBrainAppChats.ArrivalFailure.changedOriginal
    }
    retained.append(entry.recordId)
  }
  func manualAccess() throws -> BackendArrivalComposition.ManualAccess {
    manualReads += 1
    throw BackendArrivalW8Delete.Failure.manualOnly
  }
  func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease) throws -> BackendArrivalW8Delete.OwnerAnswer {
    if case .binGroups = action { binReads += 1 }
    throw BackendArrivalW8Delete.Failure.missingWriterLease
  }
  func arrivalW8Item(_ entry: ArrivalEntry) -> CloudDeleteItem? { nil }
  func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) -> CloudDeleteMark? { nil }
  func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by: CloudDeleteActor) throws -> CloudBinGroup {
    legacy += 1; throw BackendArrivalW8Delete.Failure.missingWriterLease
  }
  func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) throws -> [CloudDeleteItem] {
    legacy += 1; throw BackendArrivalW8Delete.Failure.missingWriterLease
  }
  func notHere() -> [CloudNotHereItem] { [] }
  func binGroups() -> [CloudBinGroup] { binReads += 1; return [] }
  func putBackGroup(_ group: String) throws -> [CloudDeleteItem] { legacy += 1; throw BackendArrivalW8Delete.Failure.missingWriterLease }
  func deleteForGood(_ items: [CloudDeleteItem]) throws { legacy += 1; throw BackendArrivalW8Delete.Failure.missingWriterLease }
}

private actor G18Gate {
  private var entered = false, released = false
  private var arrival: [CheckedContinuation<Void, Never>] = []
  private var waiting: [CheckedContinuation<Void, Never>] = []
  func enter() async {
    entered = true
    arrival.forEach { $0.resume() }
    arrival.removeAll()
    if !released { await withCheckedContinuation { waiting.append($0) } }
  }
  func waitUntilEntered() async { if !entered { await withCheckedContinuation { arrival.append($0) } } }
  func release() { released = true; waiting.forEach { $0.resume() }; waiting.removeAll() }
}
