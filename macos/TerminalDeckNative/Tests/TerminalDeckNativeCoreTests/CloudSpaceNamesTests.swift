import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// The fixture service with `POST /v1/space/may-go` and `/v1/project-heads` in front of it: everything else is the
/// ordinary fixture's.
private actor SpaceService: CloudTransportPort, CloudSpaceNamesPort, CloudProjectHeadsPort {
  nonisolated let feed: CloudSyncFixtureServer
  private(set) var said: [CloudSpaceNames] = []
  var failure: CloudFailure?
  init(_ feed: CloudSyncFixtureServer) { self.feed = feed }
  func fail(_ error: CloudFailure?) { failure = error }
  func forget() { said = [] }
  func nameSpace(_ names: CloudSpaceNames) async throws -> CloudSpaceAnswer {
    said.append(names)
    if let failure { throw failure }
    let from = UInt64(names.from.rawValue)!, through = UInt64(names.through.rawValue)!
    let next = from + CloudSpaceNames.page
    return .init(next: next > through ? nil : CloudSequence(next), named: names.packs.count, refused: 0)
  }
  /// The list of current project files: one entry for each publication that was taken.
  private(set) var lists: [[CloudProjectFileHead]] = []
  private(set) var listTries = 0, listAsked = 0
  private var listFailures: [CloudFailure?] = [], listThrough = CloudSequence.zero
  func refuseLists(_ next: [CloudFailure?]) { listFailures = next }
  func forgetLists() { lists = [] }
  func projectHeads(after: String?, generation: String?) async throws -> CloudProjectHeadPage? {
    listAsked += 1
    return lists.isEmpty ? nil : .init(generation: "list-\(lists.count)", through: listThrough, items: [], next: nil)
  }
  func publishProjectHeads(_ items: [CloudProjectFileHead], through: CloudSequence) async throws {
    listTries += 1
    if !listFailures.isEmpty, let failure = listFailures.removeFirst() { throw failure }
    lists.append(items); listThrough = through
  }
  func capabilities() async throws -> CloudGate { try await feed.capabilities() }
  func registerDevice(_ request: CloudDeviceRegistration) async throws -> CloudDeviceRegistrationReceipt { try await feed.registerDevice(request) }
  func devices() async throws -> CloudDeviceList { try await feed.devices() }
  func state() async throws -> CloudRemoteState { try await feed.state() }
  func commit(_ segment: CloudSegment) async throws -> CloudReceipt { try await feed.commit(segment) }
  func changes(after: CloudSequence, limit: Int) async throws -> CloudChangePage { try await feed.changes(after: after, limit: limit) }
  func prepareBlobs(_ items: [CloudBlobUpload]) async throws -> [CloudBlobTicket] { try await feed.prepareBlobs(items) }
  func finalizeBlobs(_ items: [CloudBlobFinalize]) async throws -> [CloudBlobResult] { try await feed.finalizeBlobs(items) }
  func readBlobs(ids: [String]) async throws -> [CloudBlobDownload] { try await feed.readBlobs(ids: ids) }
  func publishCheckpoint(_ request: CloudCheckpointRequest) async throws -> CloudCheckpointReceipt { try await feed.publishCheckpoint(request) }
  func checkpoint() async throws -> CloudCheckpoint? { try await feed.checkpoint() }
  func verifyCheckpoint(id: String, inventoryDigest: String, counts: CloudCounts) async throws -> [String] { try await feed.verifyCheckpoint(id: id, inventoryDigest: inventoryDigest, counts: counts) }
  func applied(brainSeq: CloudSequence, secretsSeq: CloudSequence, checkpointId: String?) async throws -> CloudAppliedReceipt { try await feed.applied(brainSeq: brainSeq, secretsSeq: secretsSeq, checkpointId: checkpointId) }
  func takeLease(_ request: CloudLeaseRequest) async throws -> CloudLease { try await feed.takeLease(request) }
  func releaseLease(resourceId: String, generation: CloudSequence) async throws { try await feed.releaseLease(resourceId: resourceId, generation: generation) }
  func events() async -> AsyncThrowingStream<CloudEvent, Error> { await feed.events() }
  func stop() async { await feed.stop() }
  func backoff(milliseconds: Int64) async throws { try await feed.backoff(milliseconds: milliseconds) }
}
/// The project folders' owner: takes the records and says which versions its files had.
private actor SpaceOwner: CloudSpaceSource, CloudProjectHeadSource {
  nonisolated let inventoryRows: [String]
  private let inner: CloudSyncFixtureAdapter
  var files: [CloudSpaceFile] = []
  var asked = 0
  init(_ inner: CloudSyncFixtureAdapter) { self.inner = inner; inventoryRows = inner.inventoryRows }
  func hold(_ next: [CloudSpaceFile]) { files = next }
  var current: [CloudCurrentProjectFile] = []
  var currentAsked = 0
  func holdCurrent(_ next: [CloudCurrentProjectFile]) { current = next }
  func currentProjectFiles(after: String?, limit: Int) async throws -> (files: [CloudCurrentProjectFile], next: String?) {
    currentAsked += 1
    let from = after.flatMap { Int($0) } ?? 0, to = min(current.count, from + limit)
    return (Array(current[from..<to]), to < current.count ? String(format: "%04d", to) : nil)
  }
  func applyCurrentProjectFiles(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt {
    try await inner.applyPrepared(prepared, origin: origin)
  }
  func replacedProjectFiles(after: String?, limit: Int) async throws -> (files: [CloudSpaceFile], next: String?) {
    asked += 1
    // One file per page, so the pages are walked too.
    let index = after.flatMap(Int.init) ?? 0
    guard index < files.count else { return ([], nil) }
    return ([files[index]], index + 1 < files.count ? String(index + 1) : nil)
  }
  func sourceInventory() async throws -> [CloudSourceInventory] { try await inner.sourceInventory() }
  func snapshot(cut: CloudSnapshotCut) async throws -> CloudDomainSnapshot { try await inner.snapshot(cut: cut) }
  func changes(after: String?) async -> AsyncThrowingStream<CloudOperation, Error> { await inner.changes(after: after) }
  func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudPreparedImport { try await inner.validateIncoming(operations, files: files) }
  func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt { try await inner.applyPrepared(prepared, origin: origin) }
  func verify(_ receipt: CloudImportReceipt) async throws -> CloudVerification { try await inner.verify(receipt) }
}

/// Cloud gives space back, the Mac half (CLOUD-SPACE-PLAN.md, step 2 b and c).
extension CloudSyncTests {
  private func spaceOp(_ entity: String, domain: String = "project-folders") throws -> CloudOperation {
    let base = try op(entity: entity, origin: secondMac)
    return .init(v: base.v, opId: base.opId, originDevice: base.originDevice, domain: domain, entityId: base.entityId, revision: base.revision,
      parents: base.parents, kind: base.kind, projectId: base.projectId, rootId: base.rootId, source: base.source, createdAt: base.createdAt,
      payload: base.payload, payloadHash: base.payloadHash)
  }
  private struct SpaceMac { let engine: CloudSyncEngine, store: CloudSyncStore, service: SpaceService, owner: SpaceOwner, me: CloudSyncTestIdentity, other: CloudSyncTestIdentity }
  private func spaceMac(owner takes: Bool = true) async throws -> SpaceMac {
    let me = CloudSyncTestIdentity(deviceId: device, seed: 7), other = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let feed = try CloudSyncFixtureServer(root: scratch(), device: me.deviceId), service = SpaceService(feed)
    let root = try scratch(), store = try makeStore(root)
    let engine = try spaceEngine(store, service, me, other)
    try await engine.register(adapter: try CloudSyncFixtureAdapter(root: root.appendingPathComponent("memory")))
    let owner = SpaceOwner(try CloudSyncFixtureAdapter(root: root.appendingPathComponent("folders"), domain: "project-folders"))
    if takes { try await engine.register(adapter: owner) }
    return .init(engine: engine, store: store, service: service, owner: owner, me: me, other: other)
  }
  private func spaceEngine(_ store: CloudSyncStore, _ service: SpaceService, _ me: CloudSyncTestIdentity, _ other: CloudSyncTestIdentity) throws -> CloudSyncEngine {
    try CloudSyncEngine(store: store, transport: service, objects: service.feed, content: makeContent(), budget: CloudSyncBudget(store: store),
      subject: subject, deviceId: me.deviceId, epoch: 1, brainDomains: ["memory", "project-folders"],
      deviceSigner: { _, payload in try me.sign(payload) }, trust: CloudSyncFixtureTrust([me, other]))
  }
  private func dueAgain(_ mac: SpaceMac) throws { try mac.store.execute("DELETE FROM metadata WHERE key=?", [Data(CloudSpaceDue.key.utf8)]) }

  /// This Mac's own piece of a project file, as it goes up.
  private func ownPiece(_ file: String, domain: String = "project-folders", bytes: Int = 3_000) throws -> CloudOperation {
    let base = try op(entity: file, text: String((0..<bytes).map { _ in "abcdefghijklmnopqrstuvwxyz0123456789".randomElement()! }))
    return .init(v: base.v, opId: base.opId, originDevice: base.originDevice, domain: domain, entityId: base.entityId, revision: base.revision,
      parents: base.parents, kind: base.kind, projectId: base.projectId, rootId: base.rootId, source: base.source, createdAt: base.createdAt,
      payload: base.payload, payloadHash: base.payloadHash)
  }

  /// The join of 26 Dec: what is signed and sent is the canonical form made the long way too, byte for byte.
  func testSpaceEveryPageAndTheQuestionAreTheSameBytesMadeEitherWay() throws {
    let question = CloudSpaceNames.question(), pages = CloudSpaceNames.pages(Array(stride(from: 1, to: 9000, by: 2)) + [9000], through: 9000, list: UUID().uuidString.lowercased())
    for page in [question] + pages {
      let bytes = try CloudSyncCanonical.encode(page)
      XCTAssertEqual(bytes, try CloudSyncCanonical.encodeByValues(page))
      XCTAssertEqual(bytes, try CloudWire.canonicalByValues(page))
      XCTAssertEqual(try JSONDecoder().decode(CloudSpaceNames.self, from: bytes), page)
    }
    XCTAssertEqual(String(decoding: try CloudSyncCanonical.encode(question), as: UTF8.self),
      #"{"from":"1","list":""# + question.list + #"","packs":[],"state":"level","through":"0"}"#)
  }

  /// "Is this Mac level?" sees every upload under way: its records stay in the queue until it is confirmed, also when he
  /// leaves their files out meanwhile.
  func testSpaceIsNotNamedWhileTwoUploadsAreUnderWay() async throws {
    for leftOut in [false, true] {
      let mac = try await spaceMac(), feed = mac.service.feed
      let a1 = try [spaceOp("a")], a2 = try [spaceOp("a")]
      try await commit(a1, as: mac.other, on: feed, then: mac.me)
      try await commit(a2, as: mac.other, on: feed, then: mac.me)
      await mac.owner.hold([.init(versions: [a2.map(\.opId), a1.map(\.opId)])])
      try mac.store.set(CloudSpaceDue.key, CloudSpaceDue(nextAt: CloudSyncBytes.now() + 60_000, taken: true))
      _ = try await mac.engine.pull()
      await mac.engine.setBrainPackPlainCap(6_000)
      _ = try await mac.engine.enqueue(try (0..<4).map { try ownPiece("mine-\($0)") })
      await feed.oneAtATime(.milliseconds(400))
      try dueAgain(mac) // level, it would ask its question at once
      let sending = Task { try await mac.engine.flush() }
      while await feed.uploadsWaiting < 2 { try await Task.sleep(for: .milliseconds(5)) }
      if leftOut { _ = try mac.store.leaveOut(domain: "project-folders") { _ in true } }
      // Refused (a send runs), and asked for: a turn beside the send reads the feed and comes to the question.
      do { _ = try await mac.engine.pull() } catch {}
      while await feed.uploadsWaiting > 0 {
        let said = await mac.service.said.count
        XCTAssertEqual(said, 0, "left out: \(leftOut)")
        try await Task.sleep(for: .milliseconds(20))
      }
      await feed.oneAtATime(nil)
      _ = try await sending.value
      let turns = await mac.engine.debugIncomingTurnsBesideSend
      XCTAssertGreaterThan(turns, 0, "it was looked at beside the uploads")
      _ = try await mac.engine.pull()
      let said = await mac.service.said.count
      XCTAssertGreaterThan(said, 0, "level again: it speaks")
      await mac.engine.stop()
    }
  }

  /// A feed page with cleared positions confirms this Mac's packs as any other; a pack of project files whose own position was
  /// cleared before its answer came is settled by its receipt; a cleared position never passes for a pack of another kind.
  func testAClearedPositionNeitherStopsNorFakesAConfirmation() async throws {
    // Cleared positions right behind and between its own packs.
    var mac = try await spaceMac(), feed = mac.service.feed
    await mac.engine.setBrainPackPlainCap(6_000)
    let mine = try (0..<6).map { try ownPiece("mine-\($0)") }
    _ = try await mac.engine.enqueue(mine)
    await feed.setLostACK()
    do { _ = try await mac.engine.flush(); XCTFail("the answer was lost") } catch {}
    let sentBefore = await feed.segmentCount()
    var gone: Set<String> = []
    for n in 0..<4 { gone.insert(try await commit([spaceOp("x\(n)")], as: mac.other, on: feed, then: mac.me).descriptor.segmentId) }
    await feed.clear(segments: gone)
    try mac.store.execute("DELETE FROM metadata WHERE key IN ('sendStopStreak','sendStoppedUntil')")
    _ = try await mac.engine.flush()
    XCTAssertEqual(try mac.store.queuedCount(), 0)
    XCTAssertGreaterThan(sentBefore, 0)
    for op in mine { XCTAssertNotNil(try mac.store.rows("SELECT seq FROM op_receipts WHERE opId=?", [Data(op.opId.utf8)]).first) }

    // Its own position was cleared.
    for domain in ["project-folders", "memory"] {
      mac = try await spaceMac(); feed = mac.service.feed
      let late = try ownPiece("late", domain: domain)
      _ = try await mac.engine.enqueue([late])
      await feed.setLostACK()
      do { _ = try await mac.engine.flush(); XCTFail("the answer was lost") } catch {}
      let taken = await feed.disk.receipts.values.map(\.segmentId)
      XCTAssertEqual(taken.count, 1)
      await feed.clear(segments: Set(taken))
      try? await mac.engine.flush()
      XCTAssertEqual(try mac.store.queuedCount(), domain == "memory" ? 1 : 0, domain)
      let known = try mac.store.rows("SELECT seq FROM op_receipts WHERE opId=?", [Data(late.opId.utf8)]).first.map { String(decoding: $0[0], as: UTF8.self) }
      XCTAssertEqual(known, domain == "memory" ? nil : "1")
      let count = await feed.segmentCount()
      XCTAssertEqual(count, 1, "nothing went up twice")
    }
  }

  func testSpaceRangesAndPagesAreExactlyTheServicesForm() throws {
    let list = "11111111-1111-4111-8111-111111111111"
    let pages = CloudSpaceNames.pages([9, 5, 6, 7, 4096, 4097, 4098, 9000, 0, 9001], through: 9000, list: list)
    XCTAssertEqual(pages.map(\.from.rawValue), ["1", "4097", "8193"])
    XCTAssertEqual(pages.map(\.packs), [["5-7", "9", "4096"], ["4097-4098"], ["9000"]], "a range never crosses a page; nothing past `through`")
    XCTAssertEqual(CloudSpaceNames.pages([], through: 4096, list: list).map(\.packs), [[]], "an empty page is said too")
    XCTAssertEqual(CloudSpaceNames.pages([1], through: 4097, list: list).count, 2)
    let every = CloudSpaceNames.pages((1...4096).filter { $0 % 2 == 1 }, through: 4096, list: list)
    XCTAssertEqual(every[0].packs.count, 2048, "the most a page can hold is what the service takes")
    XCTAssertEqual(String(decoding: try CloudSyncCanonical.encode(pages[1]), as: UTF8.self),
      #"{"from":"4097","list":"11111111-1111-4111-8111-111111111111","packs":["4097-4098"],"state":"level","through":"9000"}"#)
    XCTAssertEqual(try CloudWire.decode(CloudSpaceAnswer.self, from: Data(#"{"next":null,"named":3,"refused":1}"#.utf8)), .init(next: nil, named: 3, refused: 1))
    XCTAssertEqual(try CloudWire.decode(CloudSpaceAnswer.self, from: Data(#"{"next":"4097","named":0,"refused":0}"#.utf8)).next, CloudSequence(4097))
  }

  /// Only packs with nothing but replaced versions are named; one record that is still needed, or that nobody can name, keeps its pack.
  func testSpaceNamesOnlyPacksWhoseEveryRecordIsReplaced() async throws {
    let mac = try await spaceMac(), feed = mac.service.feed
    let a1 = try [spaceOp("a"), spaceOp("a")], a2 = try [spaceOp("a")], a3 = try [spaceOp("a")]
    let b1 = try [spaceOp("b")], b2 = try [spaceOp("b"), spaceOp("b")]
    let about = try spaceOp("about"), note = try spaceOp("note", domain: "memory"), lost = try spaceOp("never sent")
    try await commit(a1, as: mac.other, on: feed, then: mac.me)               // 1: replaced, may go
    try await commit(a2 + b1, as: mac.other, on: feed, then: mac.me)          // 2: both replaced, may go
    try await commit(a3, as: mac.other, on: feed, then: mac.me)               // 3: the newest of a
    try await commit([b2[0]], as: mac.other, on: feed, then: mac.me)          // 4: half of the newest of b
    try await commit([note], as: mac.other, on: feed, then: mac.me)           // 5
    try await commit([b2[1], about], as: mac.other, on: feed, then: mac.me)   // 6: the other half, and a record nobody names
    let c1 = try [spaceOp("c")], c2 = try [spaceOp("c")], d1 = try [spaceOp("d")]
    try await commit(c1 + [try spaceOp("about c")], as: mac.other, on: feed, then: mac.me) // 7: replaced, but beside a record nobody names
    try await commit(c2, as: mac.other, on: feed, then: mac.me)               // 8
    try await commit(d1, as: mac.other, on: feed, then: mac.me)               // 9: a newer version of d exists only here
    let ids = { (ops: [CloudOperation]) in ops.map(\.opId) }
    await mac.owner.hold([.init(versions: [ids(a3), ids(a2), ids(a1)]), .init(versions: [ids(b2), ids(b1)]),
      .init(versions: [ids(c2), ids(c1)]), .init(versions: [[lost.opId], ids(d1)])])
    _ = try await mac.engine.pull()
    var said = await mac.service.said
    XCTAssertEqual(said.map(\.packs), [[], ["1-2"]], "the question first, then the list")
    XCTAssertEqual(said[0].through, .zero, "the question reaches no position: it is not a list that names nothing")
    XCTAssertEqual(said[1].through, CloudSequence(9)); XCTAssertEqual(said[1].from, CloudSequence(1)); XCTAssertEqual(said[1].state, "level")
    // The same day nothing is said and nothing is read again, whatever is fetched.
    let asked = await mac.owner.asked
    _ = try await mac.engine.pull(); _ = try await mac.engine.pull()
    said = await mac.service.said
    XCTAssertEqual(said.count, 2)
    let askedAgain = await mac.owner.asked
    XCTAssertEqual(askedAgain, asked)
    // The next day: no question any more, one list.
    try mac.store.set(CloudSpaceDue.key, CloudSpaceDue(nextAt: 0, taken: true))
    await mac.service.forget()
    _ = try await mac.engine.pull()
    said = await mac.service.said
    XCTAssertEqual(said.map(\.packs), [["1-2"]])
  }

  /// A record set aside here (it could not be used) keeps its pack, although every record of it counts as replaced.
  func testSpaceNeverNamesAPackWithARecordSetAsideHere() async throws {
    let mac = try await spaceMac(), feed = mac.service.feed
    let a1 = try [spaceOp("a")], a2 = try [spaceOp("a")]
    try await commit(a1, as: mac.other, on: feed, then: mac.me)
    try await commit(a2, as: mac.other, on: feed, then: mac.me)
    await mac.owner.hold([.init(versions: [a2.map(\.opId), a1.map(\.opId)])])
    _ = try await mac.engine.pull()
    let origin = CloudImportOrigin(deviceId: mac.other.deviceId, sequence: CloudSequence(1))
    try mac.store.execute("INSERT INTO parked_ops(opId,domain,entityId,sourceId,projectId,bytes,origin,reason,conflict,attempts,nextAt,parkedAt) VALUES (?,?,?,?,?,?,?,?,1,0,0,0)",
      ["x", "project-folders", "a", "s", "p", "b"].map { Data($0.utf8) } + [try CloudSyncCanonical.encode(origin), Data("r".utf8)])
    XCTAssertEqual(try mac.store.spaceSetAside(), [1])
    var count = CloudSyncStore.SpaceCount()
    try mac.store.countReplaced([.init(versions: [a2.map(\.opId), a1.map(\.opId)])], through: 2, into: &count)
    XCTAssertEqual(try mac.store.spaceNames(count, setAside: [], positions: [1, 2][...]), [1])
    XCTAssertEqual(try mac.store.spaceNames(count, setAside: [1], positions: [1, 2][...]), [])
    // Its newest version is only whole past the position the list reaches to: nothing of it is replaced yet.
    var early = CloudSyncStore.SpaceCount()
    try mac.store.countReplaced([.init(versions: [a2.map(\.opId), a1.map(\.opId)])], through: 1, into: &early)
    XCTAssertTrue(early.replaced.isEmpty)
  }

  /// Switched off at the service: one small question a day, his files are not even read, and sync goes on as before.
  func testSpaceSwitchedOffIsAskedOnceADayAndCostsNothing() async throws {
    let mac = try await spaceMac(), feed = mac.service.feed
    await mac.service.fail(.remote(.init(code: "not_found", message: "Not found.", retryable: false, requestId: "r")))
    try await commit([spaceOp("a")], as: mac.other, on: feed, then: mac.me)
    for _ in 0..<4 { _ = try await mac.engine.pull() }
    let said = await mac.service.said.count, asked = await mac.owner.asked
    XCTAssertEqual(said, 1); XCTAssertEqual(asked, 0)
    let due: CloudSpaceDue = try XCTUnwrap(mac.store.value(CloudSpaceDue.key))
    XCTAssertFalse(due.taken); XCTAssertEqual(due.nextAt, CloudSyncBytes.now() + CloudSpaceDue.day, accuracy: 60_000)
    // The network: later the same day, never at the next fetch.
    try dueAgain(mac); await mac.service.fail(.unavailable)
    for _ in 0..<3 { _ = try await mac.engine.pull() }
    let after = await mac.service.said.count
    XCTAssertEqual(after, 2)
    let again: CloudSpaceDue = try XCTUnwrap(mac.store.value(CloudSpaceDue.key))
    XCTAssertEqual(again.nextAt, CloudSyncBytes.now() + CloudSpaceDue.again, accuracy: 60_000)
  }

  /// Project folders switched off by a setting (30 Dec, his MacBook): one word a day, with nothing else in it, also while
  /// packs wait here. Without the setting nothing is said: a part that has not started yet must never pass for "off".
  func testSpaceAMacWithProjectFoldersSwitchedOffSaysOffOnceADay() async throws {
    XCTAssertEqual(String(decoding: try CloudSyncCanonical.encode(CloudSpaceNames.off()), as: UTF8.self), #"{"state":"off"}"#)
    let mac = try await spaceMac(owner: false), feed = mac.service.feed
    try await commit([spaceOp("a")], as: mac.other, on: feed, then: mac.me)
    for _ in 0..<2 { _ = try await mac.engine.pull() }
    let notStarted = await mac.service.said.count
    XCTAssertEqual(notStarted, 0)
    XCTAssertEqual(try mac.store.kindWaitingRows().count, 1)
    await mac.engine.setProjectFoldersSwitchedOff { true }
    for _ in 0..<3 { _ = try await mac.engine.pull() }
    let said = await mac.service.said.map(\.state)
    XCTAssertEqual(said, ["off"])
    let due: CloudSpaceDue = try XCTUnwrap(mac.store.value(CloudSpaceDue.offKey))
    XCTAssertEqual(due.nextAt, CloudSyncBytes.now() + CloudSpaceDue.day, accuracy: 60_000)
    // On again: the first level fetch sends the ordinary question and list, and the word "off" is forgotten.
    await mac.engine.setProjectFoldersSwitchedOff { false }
    try await mac.engine.register(adapter: mac.owner)
    _ = try await mac.engine.pull()
    let after = await mac.service.said.map(\.state)
    XCTAssertEqual(after, ["off", "level", "level"])
    let forgotten: CloudSpaceDue? = try mac.store.value(CloudSpaceDue.offKey)
    XCTAssertNil(forgotten)
  }

  /// 31 Dec, T9: folders on again. The service hears it at the next fetch, also when this Mac's list is not due or cannot
  /// be made yet; until it has heard it, the word "off" is not forgotten here.
  func testSpaceProjectFoldersOnAgainAreSaidAtOnceAndUntilTheServiceHeardIt() async throws {
    let mac = try await spaceMac(owner: false), feed = mac.service.feed
    try await commit([spaceOp("a")], as: mac.other, on: feed, then: mac.me)
    await mac.engine.setProjectFoldersSwitchedOff { true }
    _ = try await mac.engine.pull()
    let tomorrow = CloudSyncBytes.now() + CloudSpaceDue.day - 60_000
    try mac.store.set(CloudSpaceDue.key, CloudSpaceDue(nextAt: tomorrow, taken: true))
    await mac.engine.setProjectFoldersSwitchedOff { false }
    try await mac.engine.register(adapter: mac.owner)
    await mac.service.fail(.unavailable)
    _ = try await mac.engine.pull()
    let kept: CloudSpaceDue? = try mac.store.value(CloudSpaceDue.offKey)
    XCTAssertNotNil(kept, "not heard yet: said again")
    await mac.service.fail(nil); await mac.service.forget()
    for _ in 0..<2 { _ = try await mac.engine.pull() }
    let said = await mac.service.said
    XCTAssertEqual(said.map(\.state), ["level"], "once, and it reaches no pack")
    XCTAssertEqual(said.first?.through, .zero)
    let forgotten: CloudSpaceDue? = try mac.store.value(CloudSpaceDue.offKey), list: CloudSpaceDue? = try mac.store.value(CloudSpaceDue.key)
    XCTAssertNil(forgotten)
    XCTAssertEqual(list?.nextAt, tomorrow, "the list keeps its own day")
  }

  /// A Mac with a pack of project files still waiting is not level: it says nothing until that pack is taken.
  func testSpaceIsNotNamedWhileProjectFilesWait() async throws {
    let mac = try await spaceMac(owner: false), feed = mac.service.feed
    let a1 = try [spaceOp("a")], a2 = try [spaceOp("a")]
    try await commit(a1, as: mac.other, on: feed, then: mac.me)
    try await commit(a2, as: mac.other, on: feed, then: mac.me)
    _ = try await mac.engine.pull()
    XCTAssertEqual(try mac.store.kindWaitingRows().count, 2)
    await mac.owner.hold([.init(versions: [a2.map(\.opId), a1.map(\.opId)])])
    let early = await mac.service.said.count
    XCTAssertEqual(early, 0)
    try await mac.engine.register(adapter: mac.owner)
    _ = try await mac.engine.pull()
    XCTAssertTrue(try mac.store.kindWaitingRows().isEmpty)
    let said = await mac.service.said.map(\.packs)
    XCTAssertEqual(said, [[], ["1"]])
  }

  /// (c) A waiting pack the service cleared leaves the list in one pass, the others are taken, and nothing asks for it again.
  func testClearedPackLeavesTheWaitingList() async throws {
    let mac = try await spaceMac(owner: false), feed = mac.service.feed
    var packs: [CloudSegment] = [], ops: [CloudOperation] = []
    for n in 0..<4 {
      let one = try spaceOp("f\(n)"); ops.append(one)
      packs.append(try await commit([one], as: mac.other, on: feed, then: mac.me))
    }
    _ = try await mac.engine.pull()
    XCTAssertEqual(try mac.store.kindWaitingRows().count, 4)
    await feed.clear(segments: [packs[1].descriptor.segmentId, packs[2].descriptor.segmentId])
    try await mac.engine.register(adapter: mac.owner)
    _ = try await mac.engine.pull()
    XCTAssertTrue(try mac.store.kindWaitingRows().isEmpty)
    XCTAssertEqual(try mac.store.rows("SELECT seq FROM applied ORDER BY seq").map { String(decoding: $0[0], as: UTF8.self) }, ["1", "4"])
    let stamps = await mac.engine.debugKindWaitingStamps
    XCTAssertEqual(stamps, 0)
    // The feed is not read again from the cleared positions.
    let before = await feed.cursors().filter { $0 < CloudSequence(4) }.count
    _ = try await mac.engine.pull(); _ = try await mac.engine.pull()
    let after = await feed.cursors().filter { $0 < CloudSequence(4) }.count
    XCTAssertEqual(after, before)
  }

  /// A locked password position (no key number) is not a cleared one; a Mac from zero reads past cleared positions.
  func testAClearedPositionIsTheServicesFormOnlyAndANewMacReadsPastIt() async throws {
    let plain = Data(#"{"seq":"7","class":"secrets","locked":true}"#.utf8), cleared = Data(#"{"seq":"7","class":"secrets","locked":true,"keyEpoch":0}"#.utf8)
    XCTAssertFalse(try JSONDecoder().decode(CloudChangeEntry.self, from: plain).isClearedPosition)
    XCTAssertTrue(try JSONDecoder().decode(CloudChangeEntry.self, from: cleared).isClearedPosition)
    let mac = try await spaceMac(), feed = mac.service.feed
    let first = try await commit([spaceOp("a")], as: mac.other, on: feed, then: mac.me)
    try await commit([spaceOp("a")], as: mac.other, on: feed, then: mac.me)
    await feed.clear(segments: [first.descriptor.segmentId])
    _ = try await mac.engine.pull()
    XCTAssertEqual(try mac.store.value("brainSeq") as CloudSequence?, CloudSequence(2))
    XCTAssertEqual(try mac.store.rows("SELECT 1 FROM applied").count, 1)
    XCTAssertTrue(try mac.store.rows("SELECT 1 FROM parked_packs").isEmpty)
  }
}

/// s69 (28 Dec): neither list had ever gone up, and at his size (76,500 files, 190,000 packs) a round must not be one long
/// step that begins anew: it goes up in portions, gives way to his own work, and goes on where it was.
private final class ListLines: @unchecked Sendable {
  private let lock = NSLock()
  private var lines: [String] = []
  func add(_ line: String) { lock.withLock { lines.append(line) } }
  func count(_ text: String) -> Int { lock.withLock { lines.filter { $0.contains(text) }.count } }
}
extension CloudSyncTests {
  /// Every door the engine asks its transport for is named in the one type that everything around the transport has.
  func testListsEveryDoorTheEngineAsksForIsNamedInTheOneType() throws {
    let core = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Sources/TerminalDeckNativeCore")
    let transport = try String(contentsOf: core.appendingPathComponent("CloudSyncTransport.swift"), encoding: .utf8)
    let start = try XCTUnwrap(transport.range(of: "public typealias CloudSyncEnginePorts = "))
    let end = try XCTUnwrap(transport.range(of: "\npublic struct", range: start.upperBound..<transport.endIndex))
    let named = Set(transport[start.upperBound..<end.lowerBound].split(whereSeparator: { !$0.isLetter }).map(String.init))
    let engine = try String(contentsOf: core.appendingPathComponent("CloudSyncEngine.swift"), encoding: .utf8)
    let asked = Set(engine.matches(of: /transport as[?!] (?:any )?\(?([A-Za-z]+)/).map { String($0.1) })
    XCTAssertGreaterThanOrEqual(asked.count, 4)
    XCTAssertEqual(asked.subtracting(named), [], "a wrapper around the transport would hide these without a word")
  }

  /// A transport without the doors is said once for each list, never taken for a service that has none.
  func testListsAMissingDoorIsSaidOnce() async throws {
    let lines = ListLines()
    CloudSyncDiagnostics.shared.setSink { lines.add($0) }
    defer { CloudSyncDiagnostics.shared.setSink(nil) }
    let me = CloudSyncTestIdentity(deviceId: device, seed: 7), feed = try CloudSyncFixtureServer(root: scratch(), device: me.deviceId)
    let root = try scratch(), store = try makeStore(root)
    let engine = try CloudSyncEngine(store: store, transport: feed, objects: feed, content: makeContent(), budget: CloudSyncBudget(store: store),
      subject: subject, deviceId: me.deviceId, epoch: 1, brainDomains: ["project-folders"],
      deviceSigner: { _, payload in try me.sign(payload) }, trust: CloudSyncFixtureTrust([me]))
    try await engine.register(adapter: SpaceOwner(try CloudSyncFixtureAdapter(root: root.appendingPathComponent("folders"), domain: "project-folders")))
    for _ in 0..<3 { _ = try await engine.pull() }
    XCTAssertEqual(lines.count("a part of this app does not pass it on"), 2)
  }

  private func listedMac(_ count: Int) async throws -> (mac: SpaceMac, files: [CloudCurrentProjectFile]) {
    let mac = try await spaceMac()
    var files: [CloudCurrentProjectFile] = []
    for n in 0..<count { files.append(try await currentFile("f\(n)", on: mac)) }
    await mac.owner.holdCurrent(files)
    await mac.engine.debugSetProjectHeadsPortion(2)
    return (mac, files)
  }
  private func currentFile(_ name: String, on mac: SpaceMac, sent: Bool = true) async throws -> CloudCurrentProjectFile {
    let piece = try spaceOp(name)
    if sent { try await commit([piece], as: mac.other, on: mac.service.feed, then: mac.me) }
    return .init(key: CloudSyncBytes.hash(Data(name.utf8)), version: UUID().uuidString.lowercased(), at: 1_000, deviceId: mac.other.deviceId, records: [piece.opId])
  }

  func testListsAFailedPortionIsSentAgainAndNeverTheOnesBeforeIt() async throws {
    let (mac, files) = try await listedMac(5)
    await mac.service.refuseLists([nil, .remote(.init(code: "rate_limited", message: "Busy.", retryable: true, requestId: "r"))])
    _ = try await mac.engine.pull(); _ = try await mac.engine.pull()
    var lists = await mac.service.lists, tries = await mac.service.listTries
    XCTAssertEqual(lists.map { $0.map(\.version) }, [files[0...1].map(\.version)])
    XCTAssertEqual(tries, 2, "the second portion waits its back-off")
    await mac.engine.debugAllowProjectHeadsPublish()
    _ = try await mac.engine.pull()
    lists = await mac.service.lists; tries = await mac.service.listTries
    XCTAssertEqual(lists.map { $0.map(\.version) }, [files[0...1], files[2...3], files[4...4]].map { $0.map(\.version) })
    XCTAssertEqual(lists.flatMap { $0 }.map(\.sequences), (1...5).map { [CloudSequence($0)] })
    XCTAssertEqual(tries, 4)
  }

  func testListsOnePortionAtATimeWhileHisOwnWorkWaits() async throws {
    let (mac, files) = try await listedMac(5)
    await mac.engine.debugRequestSend()
    for turn in 1...3 {
      _ = try await mac.engine.pull()
      let lists = await mac.service.lists.count
      XCTAssertEqual(lists, turn, "one portion, then his own work goes")
    }
    _ = try await mac.engine.pull()
    let all = await mac.service.lists.flatMap { $0 }
    XCTAssertEqual(all.map(\.version), files.map(\.version), "each file went up once")
  }

  func testListsAFileThatIsNotWholeInTheCloudHoldsNobodyUpAndARestartSendsNothingAgain() async throws {
    let (mac, files) = try await listedMac(3)
    let late = try spaceOp("late")
    let waiting = CloudCurrentProjectFile(key: CloudSyncBytes.hash(Data("late".utf8)), version: UUID().uuidString.lowercased(), at: 2_000,
      deviceId: mac.other.deviceId, records: [late.opId, files[0].records[0]])
    await mac.owner.holdCurrent([waiting] + files)
    _ = try await mac.engine.pull()
    var sent = await mac.service.lists.flatMap { $0 }.map(\.version)
    XCTAssertEqual(sent, files.map(\.version), "the other files went up")
    // A restart: another engine on the same store. The list was made today, so his files are not even looked at.
    var again = try spaceEngine(mac.store, mac.service, mac.me, mac.other)
    try await again.register(adapter: mac.owner)
    let looked = await mac.owner.currentAsked
    for _ in 0..<3 { _ = try await again.pull() }
    let lookedAgain = await mac.owner.currentAsked, lists = await mac.service.lists.count
    XCTAssertEqual(lookedAgain, looked); XCTAssertEqual(lists, 1)
    // The next round, after another restart: only the file that is whole now.
    try await commit([late], as: mac.other, on: mac.service.feed, then: mac.me)
    again = try spaceEngine(mac.store, mac.service, mac.me, mac.other)
    try await again.register(adapter: mac.owner)
    await again.debugAllowProjectHeadsPublish()
    _ = try await again.pull()
    sent = await mac.service.lists.flatMap { $0 }.map(\.version)
    XCTAssertEqual(sent, files.map(\.version) + [waiting.version])
    // The service has no list any more: all of them again.
    await mac.service.forgetLists()
    await again.projectFilesJoined(); await again.debugAllowProjectHeadsPublish()
    _ = try await again.pull()
    let all = await mac.service.lists.flatMap { $0 }.map(\.version)
    XCTAssertEqual(Set(all), Set(sent)); XCTAssertEqual(all.count, 4)
  }

  func testListsAPortionRefusedForGoodDoesNotStopTheOthers() async throws {
    let (mac, files) = try await listedMac(4)
    await mac.service.refuseLists([.remote(.init(code: "invalid_project_head", message: "No.", retryable: false, requestId: "r"))])
    for _ in 0..<3 { _ = try await mac.engine.pull() }
    var lists = await mac.service.lists.map { $0.map(\.version) }
    let tries = await mac.service.listTries
    XCTAssertEqual(lists, [files[2...3].map(\.version)]); XCTAssertEqual(tries, 2, "the refused ones wait for the next round")
    // Another computer's list on its way is not a refusal: the same portion again, after the back-off.
    await mac.service.refuseLists([.remote(.init(code: "publication_busy", message: "Busy.", retryable: false, requestId: "r"))])
    for _ in 0..<2 { await mac.engine.debugAllowProjectHeadsPublish(); _ = try await mac.engine.pull() }
    lists = await mac.service.lists.map { $0.map(\.version) }
    XCTAssertEqual(lists, [files[2...3].map(\.version), files[0...1].map(\.version)])
  }

  /// 31 Dec (row 26): a refusal that passes by itself is tried again after the back-off, not at the round of 8 hours later.
  func testListsAPassingRefusalIsTriedAgainAndStopsNobodyForGood() async throws {
    let (mac, files) = try await listedMac(4)
    let ahead = CloudFailure.remote(.init(code: "baseline_changed", message: "Later.", retryable: false, requestId: "r"))
    await mac.service.refuseLists([ahead])
    _ = try await mac.engine.pull()
    var tries = await mac.service.listTries
    XCTAssertEqual(tries, 1, "nothing after it before the back-off")
    await mac.engine.debugAllowProjectHeadsPublish()
    _ = try await mac.engine.pull()
    var lists = await mac.service.lists.map { $0.map(\.version) }
    XCTAssertEqual(lists, [files[0...1].map(\.version), files[2...3].map(\.version)])
    // One that never passes: after three tries it waits alone and the others go up.
    let more = [try await currentFile("g1", on: mac), try await currentFile("g2", on: mac), try await currentFile("g3", on: mac)]
    await mac.owner.holdCurrent(more)
    await mac.service.forgetLists(); await mac.engine.projectFilesJoined()
    await mac.service.refuseLists([ahead, ahead, ahead, ahead])
    for _ in 0..<4 { await mac.engine.debugAllowProjectHeadsPublish(); _ = try await mac.engine.pull() }
    lists = await mac.service.lists.map { $0.map(\.version) }; tries = await mac.service.listTries
    XCTAssertEqual(lists, [[more[2].version]])
    let round: CloudProjectHeadsRound? = try mac.store.value(CloudProjectHeadsRound.key)
    XCTAssertLessThanOrEqual(try XCTUnwrap(round).nextAt, CloudSyncBytes.now() + CloudSpaceDue.soon)
  }

  /// His Cloud began anew in the middle of a round: what had gone up before goes up again, into the new list.
  func testListsACloudThatBeganAnewDuringARoundGetsEveryFile() async throws {
    let (mac, files) = try await listedMac(5)
    await mac.engine.debugRequestSend()
    _ = try await mac.engine.pull()
    let first = await mac.service.lists.count
    XCTAssertEqual(first, 1)
    await mac.service.forgetLists()
    for _ in 0..<4 { _ = try await mac.engine.pull() }
    let all = await mac.service.lists.flatMap { $0 }.map(\.version)
    XCTAssertEqual(all, files.map(\.version))
  }

  /// A network that fails while the names go up costs the sending, not the count.
  func testSpaceAFailedSendingKeepsTheCount() async throws {
    let mac = try await spaceMac(), feed = mac.service.feed
    let old = try [spaceOp("a")], new = try [spaceOp("a")]
    try await commit(old, as: mac.other, on: feed, then: mac.me)
    try await commit(new, as: mac.other, on: feed, then: mac.me)
    await mac.owner.hold([.init(versions: [new.map(\.opId), old.map(\.opId)])])
    try mac.store.set(CloudSpaceDue.key, CloudSpaceDue(nextAt: 0, taken: true))
    await mac.service.fail(.unavailable)
    _ = try await mac.engine.pull()
    let asked = await mac.owner.asked
    await mac.service.fail(nil); await mac.service.forget()
    try mac.store.set(CloudSpaceDue.key, CloudSpaceDue(nextAt: 0, taken: true))
    _ = try await mac.engine.pull()
    let said = await mac.service.said.map(\.packs), again = await mac.owner.asked
    XCTAssertEqual(said, [["1"]]); XCTAssertEqual(again, asked)
  }

  /// The count of the packs that may go stops for his own work and goes on in the next turn; it never begins anew.
  func testSpaceCountGivesWayAndGoesOnWhereItWas() async throws {
    let mac = try await spaceMac(), feed = mac.service.feed
    var held: [CloudSpaceFile] = []
    for name in ["a", "b", "c"] {
      let old = try [spaceOp(name)], new = try [spaceOp(name)]
      try await commit(old, as: mac.other, on: feed, then: mac.me)
      try await commit(new, as: mac.other, on: feed, then: mac.me)
      held.append(.init(versions: [new.map(\.opId), old.map(\.opId)]))
    }
    await mac.owner.hold(held)
    try mac.store.set(CloudSpaceDue.key, CloudSpaceDue(nextAt: CloudSyncBytes.now() + 60_000, taken: true))
    _ = try await mac.engine.pull()
    try mac.store.set(CloudSpaceDue.key, CloudSpaceDue(nextAt: 0, taken: true))
    await mac.engine.setScheduledSlice(0)
    await mac.engine.debugRequestSend()
    for turn in 1...4 {
      let early = await mac.service.said.count
      XCTAssertEqual(early, 0, "turn \(turn)")
      _ = try await mac.engine.pull()
    }
    for _ in 0..<2 { _ = try await mac.engine.pull() }
    let said = await mac.service.said.map(\.packs), asked = await mac.owner.asked
    XCTAssertEqual(said, [["1", "3", "5"]]); XCTAssertEqual(asked, 3, "each file was counted once")
  }

  /// One line when a list went up, and one for each reason it cannot, not one every round.
  func testListsSayOnceWhyTheyWaitAndOnceThatTheyWentUp() async throws {
    let lines = ListLines()
    CloudSyncDiagnostics.shared.setSink { lines.add($0) }
    defer { CloudSyncDiagnostics.shared.setSink(nil) }
    let (mac, _) = try await listedMac(3)
    try mac.store.execute("INSERT INTO untrusted_devices(deviceId,firstHeldSeq,firstHeldSecretsSeq,packs,operations,byDomain,firstSeenAt) VALUES (?,?,?,CAST('1' AS INTEGER),CAST('1' AS INTEGER),?,CAST('1' AS INTEGER))",
      [Data(UUID().uuidString.lowercased().utf8), Data("1".utf8), Data(), Data("{}".utf8)])
    for _ in 0..<3 { _ = try await mac.engine.pull() }
    XCTAssertEqual(lines.count("Current project-file list is not ready (packs of a device that is not trusted on this Mac wait here)"), 1)
    XCTAssertEqual(lines.count("space: the list of packs that may go is not made (packs of a device that is not trusted on this Mac wait here)"), 1)
    let early = await mac.service.listTries, saidEarly = await mac.service.said.count
    XCTAssertEqual(early, 0); XCTAssertEqual(saidEarly, 0)
    try mac.store.execute("DELETE FROM untrusted_devices")
    for _ in 0..<3 { _ = try await mac.engine.pull() }
    XCTAssertEqual(lines.count("Current project-file list went up: 3 new or changed of 3 files"), 1)
    XCTAssertEqual(lines.count("space: 0 packs hold only replaced versions of project files; the Cloud noted 0"), 1)
  }
}
