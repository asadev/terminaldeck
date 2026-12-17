import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

final class ArrivalB9PolicyTests: XCTestCase, @unchecked Sendable {
  func testAllowBinFalseRefusesBeforeEveryManualOrHistoryRead() async throws {
    let reads = Reads(), coordinator = coordinator(reads: reads)
    for operation in 0..<4 {
      do {
        switch operation {
        case 0: _ = try await coordinator.contents(allowBin: false)
        case 1: _ = try await coordinator.open("any", version: nil, allowBin: false)
        case 2: _ = try await coordinator.retainedGroups(projectId: nil, allowBin: false)
        default:
          let item = BackendArrivalB9KeeperTransactions.manualItem(.init(id: "fixture", kind: "memory", name: "Fixture"), kind: .memory, bytes: 0, at: 1)
          _ = try await coordinator.useVersion(item, version: .init(id: "fixture-version", at: 1, device: "Fixture computer", bytes: 0, keptUntil: 1), allowBin: false)
        }
        XCTFail("Tool obtained a Bin capability")
      } catch BackendArrivalW8Delete.Failure.manualOnly { }
    }
    let count = await reads.count
    XCTAssertEqual(count, 0)
  }

  func testGroupedAttributionKeepsPersonReadableDeviceSessionAndDate() throws {
    let actor = ArrivalB9Fixtures.actor(by: .ai)
    let item = CloudDeleteItem(id: "memory:note", kind: "memory", name: "Decision")
    let groups = RecordsDeleteLedger.groups([(item, actor)])
    let group = try XCTUnwrap(groups.first)
    XCTAssertEqual(group.macName, "Fixture computer")
    XCTAssertEqual(group.session, "Fixture session")
    XCTAssertEqual(group.agent, "Fixture agent")
    XCTAssertEqual(group.at, actor.at)
    XCTAssertEqual(group.items.first?.name, "Decision")
    XCTAssertTrue(group.title.contains("AI"))
  }

  func testPutBackUnionPreservesInterveningCurrentHead() throws {
    let restored = try ArrivalB9Fixtures.entry(version: ArrivalB9Fixtures.otherVersion)
    let other = try ArrivalB9Fixtures.entry(record: "other-work")
    let removed = try ArrivalB9Fixtures.pending().entries[0]
    let union = try BackendArrivalW8Delete.restoring([restored], into: [removed, other], group: ArrivalB9Fixtures.group)
    XCTAssertTrue(union.contains(restored))
    XCTAssertTrue(union.contains(other))
    XCTAssertTrue(union.contains(removed))
  }

  func testPutBackCannotReplaceNewerLiveMaterialOrAnotherGroupsRemoval() throws {
    let restored = try ArrivalB9Fixtures.entry(version: ArrivalB9Fixtures.otherVersion)
    let live = try ArrivalB9Fixtures.entry()
    let another = try ArrivalB9Fixtures.pending(group: ArrivalB9Fixtures.otherGroup).entries[0]
    for current in [live, another] {
      let union = try BackendArrivalW8Delete.restoring([restored], into: [current], group: ArrivalB9Fixtures.group)
      XCTAssertEqual(union, [current])
    }
  }

  func testMissingAuthenticatedServiceTimeRefusesReceiveCatalog() async throws {
    let signed = try await ArrivalB9Fixtures.verified([ArrivalB9Fixtures.entry()], committedAt: nil)
    do {
      try await coordinator().catalog(signed.index, publication: signed.answer)
      XCTFail("Local time substituted for authenticated acceptance")
    } catch BackendArrivalW8Delete.Failure.invalidHistory { }
  }

  func testForeignAccountVerifiedCutCannotBecomeRemovalAuthority() async throws {
    let signed = try await ArrivalB9Fixtures.verified([ArrivalB9Fixtures.entry()])
    do {
      try await coordinator(subject: ArrivalB9Fixtures.otherSubject).catalog(signed.index, publication: signed.answer)
      XCTFail("A foreign account supplied keeper authority")
    } catch BackendArrivalW8Delete.Failure.invalidHistory { }
  }

  func testVerifiedAnswerCannotBePairedWithADifferentPublication() async throws {
    let first = try await ArrivalB9Fixtures.verified([ArrivalB9Fixtures.entry()])
    let second = try await ArrivalB9Fixtures.verified([ArrivalB9Fixtures.entry()])
    do {
      try await coordinator().catalog(first.index, publication: second.answer)
      XCTFail("Unrelated signed answer substituted for verified capability")
    } catch BackendArrivalW8Delete.Failure.invalidHistory { }
  }

  func testSignedRemovalAssociationReachesSamePrePlacementCoordinator() async throws {
    let pending = try ArrivalB9Fixtures.pending()
    let verified = try await ArrivalB9Fixtures.verified(pending.entries, intent: pending.intent)
    let owner = coordinator()
    try await owner.catalog(verified.index, publication: verified.answer)
    let generation = try BackendArrivalW8Delete.Generation(answer: verified.answer, verified: verified.index)
    XCTAssertEqual(generation.intent, pending.intent)
    XCTAssertEqual(generation.committedAt, verified.answer.committedAt)
  }

  func testAccountAndAttachmentCancellationRejectFinalSynchronousMutation() throws {
    for retiredAccount in [false, true] {
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let lease = BackendArrivalW8Delete.Lease(account: account, attachment: attachment)
      if retiredAccount { account.invalidate() } else { attachment.invalidate() }
      var writes = 0
      XCTAssertThrowsError(try lease.withMutation { writes += 1 })
      XCTAssertEqual(writes, 0)
    }
  }

  func testSameLifetimeCarveoutDoesNotRecursivelyAcquireItsLock() throws {
    let lifetime = CloudArrivalWriteLifetime(), lease = BackendArrivalW8Delete.Lease(account: lifetime, attachment: lifetime)
    var writes = 0
    try lease.withMutation { writes += 1 }
    XCTAssertEqual(writes, 1)
  }

  func testSuspendedCallerCannotWriteAfterAttachmentRetires() async throws {
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let lease = BackendArrivalW8Delete.Lease(account: account, attachment: attachment)
    try lease.check()
    await Task.yield()
    attachment.invalidate()
    XCTAssertThrowsError(try lease.withMutation { "unexpected write" })
  }

  @MainActor func testOldAccountDetachDoesNotClearNewManualProxy() async throws {
    let old = coordinator(), new = coordinator(), presentation = NativeArrivalWavePresentation()
    let oldAttachment = NativeArrivalW8DeleteFactory.attachment(coordinator: old, presentation: presentation)
    let newAttachment = NativeArrivalW8DeleteFactory.attachment(coordinator: new, presentation: presentation)
    try await oldAttachment.start()
    try await newAttachment.start()
    await oldAttachment.stop()
    let owners = await presentation.deleteOwners()
    XCTAssertTrue(owners.isEmpty)
    // A new live hook returns the new empty owner set. An old stopped hook would report unavailable.
    XCTAssertNil(owners["arrival-unavailable"])
    await newAttachment.stop()
  }

  func testDurableLocalMarksSurviveNewerVersionAndAnotherOwnersMark() async throws {
    let root = try scratch(), store = try await memory(root)
    for mark in [CloudLocalMark.notOnThisMac, .onlyOnThisMac] {
      try await store.b9SetMark("hoot/notes/decision.md", mark)
      try await store.b9SetMark("hoot/notes/another.md", .notOnThisMac)
      let lease = BackendArrivalW8Delete.Lease(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime())
      let newer = try ArrivalB9Fixtures.entry(version: ArrivalB9Fixtures.otherVersion)
      let policy = coordinator(mark: { _, lease in try await store.arrivalW8Mark(path: "hoot/notes/decision.md", lease: lease) })
      let disposition = try await policy.disposition(newer)
      XCTAssertEqual(disposition, mark == .notOnThisMac ? .notOnThisDevice : .onlyOnThisDevice)
      let untouched = try await store.arrivalW8Mark(path: "hoot/notes/another.md", lease: lease)
      XCTAssertEqual(untouched?.mark, .notOnThisMac)
    }
    await store.close()
    let reopened = try await memory(root)
    let lease = BackendArrivalW8Delete.Lease(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime())
    let persisted = try await reopened.arrivalW8Mark(path: "hoot/notes/decision.md", lease: lease)
    XCTAssertEqual(persisted?.mark, .onlyOnThisMac)
    await reopened.close()
  }

  func testI05AccountMarkRowTravelsWhenMemoryIsOff() async throws {
    let reads = Reads(), owner = coordinator(reads: reads, enabled: false)
    let ordinary = try ArrivalB9Fixtures.entry()
    let account = ArrivalEntry(kind: ordinary.kind, recordId: "account-mark", projectId: nil, rootId: nil,
      versionId: ordinary.versionId, parents: [], originDeviceId: ordinary.originDeviceId, modifiedAt: ordinary.modifiedAt,
      storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: "record",
      payload: CloudValue(.object([.init("row", .string(CloudSyncChoices.accountMarksRow))])), rawBytes: .zero,
      rawSha256: CloudSyncBytes.hash(Data()), slices: [])
    let markDisposition = try await owner.disposition(account), normalDisposition = try await owner.disposition(ordinary)
    XCTAssertEqual(markDisposition, .required)
    XCTAssertEqual(normalDisposition, .syncOff)
  }

  func testCloudOnlyMemoryDeletePreservesActualDeviceBytes() async throws {
    let root = try scratch(), store = try await memory(root)
    let path = "hoot/notes/decision.md", file = root.appendingPathComponent("memory").appendingPathComponent(path)
    let bytes = Data("---\nid: decision\nseat: hoot\ntype: note\n---\n# Decision\nRetained work.\n".utf8)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try bytes.write(to: file)
    _ = try await store.reindex()
    try await store.cloudCaptureChangedFiles(paths: [path])
    try await store.b9OpenDeleteGate()
    let item = CloudDeleteItem(id: "memory:" + path, kind: "memory", name: "Decision", place: path)
    _ = try await store.deleteItems([item], scope: .cloud, by: ArrivalB9Fixtures.actor())
    XCTAssertEqual(try Data(contentsOf: file), bytes)
    let mark = try await store.arrivalW8Mark(path: path, lease: .init(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime()))
    XCTAssertEqual(mark?.mark, .onlyOnThisMac)
    await store.close()
  }

  func testBringBackClearsOnlySelectedActualMemoryMark() async throws {
    let root = try scratch(), store = try await memory(root)
    let path = "hoot/notes/decision.md", file = root.appendingPathComponent("memory").appendingPathComponent(path)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("# A current local decision\n".utf8).write(to: file)
    _ = try await store.reindex()
    try await store.b9SetMark(path, .onlyOnThisMac)
    try await store.b9SetMark("hoot/notes/other.md", .notOnThisMac)
    _ = try await store.bringBack([.init(id: "memory:" + path, kind: "memory", name: "Decision", place: path)], to: .cloud)
    let lease = BackendArrivalW8Delete.Lease(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime())
    let selected = try await store.arrivalW8Mark(path: path, lease: lease), other = try await store.arrivalW8Mark(path: "hoot/notes/other.md", lease: lease)
    XCTAssertNil(selected)
    XCTAssertEqual(other?.mark, .notOnThisMac)
    await store.close()
  }

  func testAttributableAIDefaultEverywhereHasNoNewItemLimit() throws {
    let rows = try (0..<128).map { try ArrivalB9Fixtures.entry(record: "note-" + String($0)) }
    let intent = ArrivalB9Fixtures.actor(by: .ai).intent(place: "", scope: .everywhere)
    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: rows, intent: intent)
    XCTAssertEqual(pending.intent.scope, "everywhere")
    XCTAssertEqual(pending.entries.count, rows.count)
    XCTAssertEqual(pending.intent.session, "Fixture session")
  }

  func testExplicitAICloudOnlyKeepsCapturedScope() throws {
    let pending = try ArrivalB9Fixtures.pending(scope: .cloud, by: .ai)
    XCTAssertEqual(pending.intent.scope, "cloud")
    XCTAssertEqual(pending.intent.by, "ai")
    XCTAssertEqual(pending.intent.agent, "Fixture agent")
  }

  func testMissingWitnessedAISessionIsUnavailableRatherThanInvented() throws {
    let actor = CloudDeleteActor(by: .ai, mac: ArrivalB9Fixtures.device, macName: "Fixture computer", at: 1_000, group: ArrivalB9Fixtures.group)
    XCTAssertThrowsError(try BackendArrivalB9KeeperTransactions.pending(entries: [ArrivalB9Fixtures.entry()], intent: actor.intent(place: "note", scope: .everywhere)))
  }

  func testFailedCutCannotCreatePendingDeleteAuthority() async throws {
    let reads = Reads(), owner = coordinator(reads: reads)
    do {
      try await owner.accept(entries: [], projectId: nil, complete: false)
      XCTFail("Incomplete inventory accepted")
    } catch BackendArrivalW8Delete.Failure.incompleteCatalog { }
    let count = await reads.count
    XCTAssertEqual(count, 0)
  }

  func testAIToolDoorCannotReachAnUnderlyingBinOwner() async throws {
    let actual = BinProbe()
    let door = BackendCloudDeleteDoor(targets: { [] }, owners: { ["probe": actual] },
      thisMac: { .init(id: ArrivalB9Fixtures.device, name: "Fixture computer") }, gateOpen: { true })
    let owners = await door.owners()
    let owner = try XCTUnwrap(owners["probe"])
    do { _ = try await owner.binGroups(); XCTFail("AI reached Bin") }
    catch BackendArrivalW8Delete.Failure.manualOnly { }
    do { _ = try await owner.putBackGroup("fixture"); XCTFail("AI reached Put back") }
    catch BackendArrivalW8Delete.Failure.manualOnly { }
    do { try await owner.deleteForGood([]); XCTFail("AI reached purge") }
    catch BackendArrivalW8Delete.Failure.manualOnly { }
    let reads = await actual.binCalls
    XCTAssertEqual(reads, 0)
  }

  private actor BinProbe: CloudDeleteOwning {
    var binCalls = 0
    func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by actor: CloudDeleteActor) throws -> CloudBinGroup { throw ArrivalFailure.unavailable }
    func bringBack(_ items: [CloudDeleteItem], to destination: CloudBringBackDestination) -> [CloudDeleteItem] { items }
    func notHere() -> [CloudNotHereItem] { [] }
    func binGroups() -> [CloudBinGroup] { binCalls += 1; return [] }
    func putBackGroup(_ group: String) -> [CloudDeleteItem] { binCalls += 1; return [] }
    func deleteForGood(_ items: [CloudDeleteItem]) { binCalls += 1 }
  }

  private actor Reads { var count = 0; func hit() { count += 1 } }
  private func coordinator(subject: String = ArrivalB9Fixtures.subject, reads: Reads = Reads(), enabled: Bool = true,
    mark: @escaping @Sendable (ArrivalEntry, BackendArrivalW8Delete.Lease) async throws -> CloudDeleteMark? = { _, _ in nil }) -> BackendArrivalW8Delete {
    BackendArrivalW8Delete(subject: subject, deviceId: ArrivalB9Fixtures.device, lifetime: CloudArrivalWriteLifetime(), ports: .init(
      check: {}, syncEnabled: { _ in enabled }, mark: mark, target: { _ in nil }, owners: { [:] },
      manuals: { await reads.hit(); return [] }, history: { _, _ in await reads.hit(); throw ArrivalFailure.unavailable },
      publish: { _, _ in await reads.hit(); throw ArrivalFailure.unavailable }, sourceChanged: { _ in }, macName: { _ in "Fixture computer" }))
  }
  private func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-b9-policy-" + UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return root
  }
  private func memory(_ root: URL) async throws -> DeckMemoryStore {
    let store = try DeckMemoryStore(root: root.appendingPathComponent("memory"), dataRoot: root.appendingPathComponent("data"),
      embedder: nil, watch: false, now: { Date(timeIntervalSince1970: 1_000) })
    try await store.start()
    try await store.cloudResumeCapture(stateRoot: root.appendingPathComponent("data/cloud/" + String(repeating: "a", count: 64) + "/memory"))
    await store.cloudSetDevice(ArrivalB9Fixtures.device)
    await store.cloudSetClock { 1_000_000 }
    return store
  }
}

/// Fixture-only access to this actual owner's existing attached mark tables. No production setter.
extension DeckMemoryStore {
  fileprivate func b9SetMark(_ path: String, _ mark: CloudLocalMark) throws {
    try CloudDeleteState(memory: db).putMark(.init(place: path, mark: mark, at: 1_000_000))
  }
  fileprivate func b9OpenDeleteGate() throws {
    cloudAccountMacs = [ArrivalB9Fixtures.device]
    try setSetting(CloudDeleteGate.value(at: 1_000_000), key: CloudDeleteGate.key(device: ArrivalB9Fixtures.device), owner: nil)
  }
}
