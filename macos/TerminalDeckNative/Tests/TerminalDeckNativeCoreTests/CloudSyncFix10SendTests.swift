import Foundation
import XCTest
@testable import TerminalDeckNativeCore

/// fix10 (23 Dec 2026, his Mac mini with project folders on): the history of 5 retired registrations was released
/// inside a send's incoming turn as ONE pass over the feed (about 2 s a pack), so each send moved 1 to 22 records in
/// 2 to 8 minutes and project-file parts piled up to the 256 MB queue cap; only a 503 on a download ended the pass,
/// and that 503 paused the whole account and ended the send.

private actor Fix10HistoryTrust: CloudDeviceTrustPort {
  let current: CloudSyncFixtureTrust
  var history: [String: CloudHistoricalDeviceKey] = [:]
  init(_ current: CloudSyncFixtureTrust) { self.current = current }
  func remember(_ id: String, key: CloudHistoricalDeviceKey) { history[id] = key }
  func trustedSigningKey(deviceId: String) async -> CloudPublicJWK? { await current.trustedSigningKey(deviceId: deviceId) }
  func historicalSigningKey(deviceId: String) -> CloudHistoricalDeviceKey? { history[deviceId] }
}

/// An owner whose applies take time, like project-folder packs placing files (about 2 s each on his Mac).
private actor Fix10SlowOwner: CloudDomainAdapter {
  nonisolated let inventoryRows: [String]
  let domain: String
  var ids: [String] = []
  var delay: Duration = .zero
  var onFirstApply: (@Sendable () async -> Void)?
  init(domain: String, row: String) { self.domain = domain; inventoryRows = [row] }
  func slowDown(_ delay: Duration) { self.delay = delay }
  func whenFirstApplied(_ action: @escaping @Sendable () async -> Void) { onFirstApply = action }
  func count() -> Int { ids.count }
  func order() -> [String] { ids }
  func sourceInventory() -> [CloudSourceInventory] {
    [.init(sourceId: "fix10-" + domain, inventoryRow: inventoryRows[0], domain: domain, items: ids.count, bytes: 0, complete: true, blockedReasons: [])]
  }
  func snapshot(cut: CloudSnapshotCut) -> CloudDomainSnapshot { .init(cut: cut, operations: [], files: [], coverage: []) }
  func changes(after: String?) -> AsyncThrowingStream<CloudOperation, Error> { AsyncThrowingStream { $0.finish() } }
  func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) throws -> CloudPreparedImport {
    try CloudSyncPack.validate(operations)
    return .init(preparationId: UUID().uuidString.lowercased(), operations: operations, files: files)
  }
  func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt {
    if delay > .zero { try await Task.sleep(for: delay) }
    ids += prepared.operations.map(\.opId)
    if let action = onFirstApply { onFirstApply = nil; await action() }
    return .init(preparationId: prepared.preparationId, inventoryRow: inventoryRows[0],
      results: prepared.operations.map { .init(entityId: $0.entityId, status: .applied) },
      counts: .init(domains: 1, records: prepared.operations.count, files: 0, bytes: 0, blocked: 0))
  }
  func verify(_ receipt: CloudImportReceipt) -> CloudVerification { .init(verified: true, counts: receipt.counts, reasons: []) }
}

/// Answers a download with a busy status `busy` times, then with three bytes; counts what reached it per run.
private final class Fix10BusyHTTP: URLProtocol, @unchecked Sendable {
  static let lock = NSLock()
  nonisolated(unsafe) static var plans: [String: (status: Int, times: Int)] = [:]
  nonisolated(unsafe) static var hits: [String: Int] = [:]
  static func plan(_ run: String, status: Int, times: Int) { lock.withLock { plans[run] = (status, times) } }
  static func count(_ run: String) -> Int { lock.withLock { hits[run] ?? 0 } }
  override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "busy.test" }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let run = request.value(forHTTPHeaderField: "X-Fixture-Run") ?? "missing"
    let status: Int = Self.lock.withLock {
      hitsAdd(run)
      guard var plan = Self.plans[run], plan.times > 0 else { return 200 }
      plan.times -= 1; Self.plans[run] = plan
      return plan.status
    }
    let body = status == 200 ? Data([1, 2, 3]) : Data()
    client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Length": String(body.count), "Retry-After": "1"])!, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: body)
    client?.urlProtocolDidFinishLoading(self)
  }
  private func hitsAdd(_ run: String) { Self.hits[run, default: 0] += 1 }
  override func stopLoading() {}
}

extension CloudSyncTests {
  private func fix10Piece(_ index: Int, origin: String? = nil) throws -> CloudOperation {
    let from = origin ?? device
    let base = try op(entity: "project-file-\(index)", origin: from)
    return .init(v: base.v, opId: base.opId, originDevice: from, domain: "project-folders", entityId: base.entityId,
      revision: base.revision, parents: [], kind: .put, projectId: base.projectId,
      source: .init(sourceId: "fix10-project-folders", recordId: base.opId), createdAt: base.createdAt,
      payload: base.payload, payloadHash: base.payloadHash)
  }

  /// (a) The stall: with project folders on, his own record and his project-file parts both go up while a retired
  /// registration's long history is still being released; the release gives way at the slice, goes on afterwards
  /// and keeps its feed order.
  func testFix10SendGoesOutWhileRetiredHistoryIsReleased() async throws {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), old = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let trust = Fix10HistoryTrust(try CloudSyncFixtureTrust([mac]))
    let store = try makeStore(scratch())
    let memory = Fix10SlowOwner(domain: "memory", row: "I01"), folders = Fix10SlowOwner(domain: "project-folders", row: "I26")
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: ["memory", "project-folders"],
      deviceSigner: { _, bytes in try mac.sign(bytes) }, trust: trust)
    try await engine.register(adapter: memory)
    try await engine.register(adapter: folders)
    var history: [String] = []
    for index in 0..<40 {
      let operation = try op(entity: "old-\(index)", origin: old.deviceId)
      history.append(operation.opId)
      _ = try await commit([operation], as: old, on: server, then: mac)
    }
    _ = try await engine.pull()
    XCTAssertEqual(try store.heldRows().first?.packs, 40, "the retired registration's packs wait for its key")
    await trust.remember(old.deviceId, key: .init(key: try old.jwk(), registeredAt: 1, stoppedAt: 2_000))
    await memory.slowDown(.milliseconds(25))
    await engine.setScheduledSlice(0.05)
    // His own waiting work: a memory record and two project-file parts (project folders on).
    let mine = try op(entity: "mine", origin: device)
    _ = try await engine.enqueue([mine])
    _ = try await engine.enqueue([fix10Piece(0), fix10Piece(1)])
    // The account says the history keys are available (as at 13:33:14Z on his Mac).
    _ = try await engine.releaseHeld(deviceIds: [old.deviceId])
    let sending = Task { try await engine.flush() }
    var appliedWhenSent: Int?, ownSequences: [String: CloudSequence] = [:]
    let deadline = Date().addingTimeInterval(20)
    while appliedWhenSent == nil, Date() < deadline {
      let own = try await server.changes(after: .zero, limit: 128).segments.filter { $0.deviceId == device }
      if own.count >= 2 {
        appliedWhenSent = await memory.count()
        for entry in own { if let domain = entry.domains?.first { ownSequences[domain] = entry.seq } }
      } else { try await Task.sleep(for: .milliseconds(2)) }
    }
    _ = try await sending.value
    let sentWhileReleasing = try XCTUnwrap(appliedWhenSent, "both of his packs went up")
    XCTAssertLessThan(sentWhileReleasing, 40, "his record and file parts did not wait for the whole release")
    XCTAssertEqual(try store.queuedCount(), 0)
    let recordAt = try XCTUnwrap(ownSequences["memory"]), partsAt = try XCTUnwrap(ownSequences["project-folders"])
    XCTAssertLessThan(UInt64(recordAt.rawValue) ?? .max, UInt64(partsAt.rawValue) ?? 0, "records before file parts (C79/C91)")
    // The release goes on afterwards, by itself, in feed order and complete. Each fetch takes at least one pack; a 50-ms slice
    // has room for one or two of 25 ms, so all of them took 22 to 27 fetches (26 Dec) and the old bound of 20 was too few.
    var rounds = 0
    while try !store.heldRows().isEmpty, rounds <= history.count { _ = try await engine.pull(); rounds += 1 }
    let applied = await memory.order()
    XCTAssertEqual(applied, history, "every released pack once, in feed order")
    XCTAssertTrue(try store.heldRows().isEmpty)
  }

  /// (a, live 0.23.7.11) The history keys arrive while a fetch is already past its release step (on his Mac: inside
  /// catch-up); the next pack of that registration starts the release from inside its own apply. That release gives
  /// way at the slice as well: his packs go up, the pack waits with the rest and everything arrives once, in order.
  func testFix10ReleaseStartedByANewerPackGivesWayToTheSend() async throws {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), old = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let peer = CloudSyncTestIdentity(deviceId: thirdMac, seed: 9)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let trust = Fix10HistoryTrust(try CloudSyncFixtureTrust([mac, peer]))
    let store = try makeStore(scratch())
    let memory = Fix10SlowOwner(domain: "memory", row: "I01"), folders = Fix10SlowOwner(domain: "project-folders", row: "I26")
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: ["memory", "project-folders"],
      deviceSigner: { _, bytes in try mac.sign(bytes) }, trust: trust)
    try await engine.register(adapter: memory)
    try await engine.register(adapter: folders)
    var history: [String] = []
    for index in 0..<40 {
      let operation = try op(entity: "old-\(index)", origin: old.deviceId)
      history.append(operation.opId)
      _ = try await commit([operation], as: old, on: server, then: mac)
    }
    _ = try await engine.pull()
    XCTAssertEqual(try store.heldRows().first?.packs, 40)
    // Later in the feed: a window of eight packs of a trusted Mac (judged ahead together), then a newer pack of the
    // retired registration, judged after the keys came.
    var fromPeer: [String] = []
    for index in 0..<CloudSyncEngine.parallelEntryDownloads {
      let operation = try fix10Piece(100 + index, origin: peer.deviceId)
      fromPeer.append(operation.opId)
      _ = try await commit([operation], as: peer, on: server, then: mac)
    }
    let newer = try op(entity: "old-newer", origin: old.deviceId)
    _ = try await commit([newer], as: old, on: server, then: mac)
    // The keys arrive while this fetch applies the trusted pack, after its release step.
    let oldKey = try old.jwk()
    await folders.whenFirstApplied { await trust.remember(old.deviceId, key: .init(key: oldKey, registeredAt: 1, stoppedAt: 2_000)) }
    await memory.slowDown(.milliseconds(40))
    await engine.setScheduledSlice(0.2)
    _ = try await engine.enqueue([op(entity: "mine", origin: device)])
    _ = try await engine.enqueue([fix10Piece(0), fix10Piece(1)])
    // The account asked for the release before it had the keys: nothing released yet, a fetch is asked for.
    _ = try await engine.releaseHeld(deviceIds: [old.deviceId])
    let sending = Task { try await engine.flush() }
    var appliedWhenSent: Int?
    let deadline = Date().addingTimeInterval(20)
    while appliedWhenSent == nil, Date() < deadline {
      let own = try await server.changes(after: .zero, limit: 128).segments.filter { $0.deviceId == device }
      if own.count >= 2 { appliedWhenSent = await memory.count() } else { try await Task.sleep(for: .milliseconds(2)) }
    }
    _ = try await sending.value
    let sentWhileReleasing = try XCTUnwrap(appliedWhenSent, "both of his packs went up")
    XCTAssertLessThan(sentWhileReleasing, 40, "his packs did not wait for the release the newer pack started")
    var rounds = 0
    while try !store.heldRows().isEmpty, rounds < 20 { _ = try await engine.pull(); rounds += 1 }
    let applied = await memory.order(), placed = await folders.order()
    XCTAssertEqual(placed, fromPeer)
    XCTAssertEqual(applied, history + [newer.opId], "every pack once; the registration's packs in feed order")
  }

  /// Project-file parts as the folder owner queues them (I26): one 32 KB piece of a file, base64 inside its record,
  /// which does not compress, so a pack carries about five of them.
  private func fix10RealPart(_ index: Int) throws -> CloudOperation {
    var chunk = Data(count: 32 * 1024)
    for offset in 0..<chunk.count { chunk[offset] = UInt8.random(in: 0...255) }
    let key = "terminal-deck/notes/part-\(index).md", version = UUID().uuidString.lowercased()
    let part = CloudBrainMemoryPart(storeId: "fix10-store", inventoryRow: "I26", key: key, version: version,
      resourceHash: CloudSyncBytes.hash(chunk), bytes: String(chunk.count), index: 0, count: 1, parents: [], data: chunk.base64EncodedString())
    let payload = try JSONDecoder().decode(CloudValue.self, from: CloudSyncCanonical.encode(part))
    let id = UUID().uuidString.lowercased()
    return .init(v: 1, opId: id, originDevice: device, domain: "project-folders", entityId: UUID().uuidString.lowercased(), revision: id,
      parents: [], kind: .put, projectId: "fixture-project", source: .init(sourceId: "projects", recordId: key), createdAt: 1000,
      payload: payload, payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(payload)))
  }

  /// (a, live 0.23.7.12) 60 real-size project-file parts (about 12 packs) go up while a retired registration's long
  /// release runs: no pack waits for a backlog turn of its own; the release takes a turn at most once per slice
  /// beside the send and finishes afterwards, in order.
  func testFix10RealProjectFilePartsGoUpWhileAReleaseRuns() async throws {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), old = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let trust = Fix10HistoryTrust(try CloudSyncFixtureTrust([mac]))
    let store = try makeStore(scratch())
    let memory = Fix10SlowOwner(domain: "memory", row: "I01"), folders = Fix10SlowOwner(domain: "project-folders", row: "I26")
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: ["memory", "project-folders"],
      deviceSigner: { _, bytes in try mac.sign(bytes) }, trust: trust)
    try await engine.register(adapter: memory)
    try await engine.register(adapter: folders)
    var history: [String] = []
    for index in 0..<60 {
      let operation = try op(entity: "old-\(index)", origin: old.deviceId)
      history.append(operation.opId)
      _ = try await commit([operation], as: old, on: server, then: mac)
    }
    _ = try await engine.pull()
    XCTAssertEqual(try store.heldRows().first?.packs, 60)
    await trust.remember(old.deviceId, key: .init(key: try old.jwk(), registeredAt: 1, stoppedAt: 2_000))
    await memory.slowDown(.milliseconds(100))
    await engine.setScheduledSlice(2)
    var parts: [CloudOperation] = []
    for index in 0..<120 { parts.append(try fix10RealPart(index)) }
    for start in stride(from: 0, to: parts.count, by: 16) { _ = try await engine.enqueue(Array(parts[start..<min(parts.count, start + 16)])) }
    _ = try await engine.releaseHeld(deviceIds: [old.deviceId])
    let began = Date()
    let sending = Task { try await engine.flush() }
    var appliedWhenSent: Int?, packs = 0, elapsed: TimeInterval = 0
    let deadline = Date().addingTimeInterval(60)
    while appliedWhenSent == nil, Date() < deadline {
      let own = try await server.changes(after: .zero, limit: 128).segments.filter { $0.deviceId == device }
      if own.reduce(0, { $0 + ($1.opCount ?? 0) }) >= parts.count { appliedWhenSent = await memory.count(); packs = own.count; elapsed = Date().timeIntervalSince(began) }
      else { try await Task.sleep(for: .milliseconds(2)) }
    }
    _ = try await sending.value
    _ = try XCTUnwrap(appliedWhenSent, "all 120 parts went up")
    let turns = await engine.debugIncomingTurnsBesideSend
    XCTAssertGreaterThanOrEqual(packs, 16, "real parts: a few per pack (\(packs) packs)")
    // Before: one backlog turn of a whole slice beside EVERY pack's upload (his Mac: ~15 parts a minute).
    XCTAssertLessThanOrEqual(turns, Int(elapsed / 2) + 2, "the release took \(turns) turns beside \(packs) pack uploads in \(Int(elapsed)) s")
    XCTAssertGreaterThan(turns, 0, "the release still had its turns during the send")
    XCTAssertEqual(try store.queuedCount(), 0)
    var rounds = 0
    while try !store.heldRows().isEmpty, rounds < 80 { _ = try await engine.pull(); rounds += 1 }
    let applied = await memory.order()
    XCTAssertEqual(applied, history, "the release finished afterwards, every pack once, in feed order")
  }

  /// fix11: an engine with a slow memory owner and a project-folders owner, 'history' packs of a retired registration
  /// held on this Mac and (when `remember`) its key known.
  private func fix11Engine(history count: Int, applyDelay: Duration, slice: TimeInterval, remember: Bool,
    peerPack: Bool = false) async throws
    -> (engine: CloudSyncEngine, store: CloudSyncStore, server: CloudSyncFixtureServer, memory: Fix10SlowOwner,
        history: [String], peer: String?, rememberKey: @Sendable () async throws -> Void) {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7), old = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let other = CloudSyncTestIdentity(deviceId: thirdMac, seed: 9)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let trust = Fix10HistoryTrust(try CloudSyncFixtureTrust([mac, other]))
    let store = try makeStore(scratch())
    let memory = Fix10SlowOwner(domain: "memory", row: "I01"), folders = Fix10SlowOwner(domain: "project-folders", row: "I26")
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: ["memory", "project-folders"],
      deviceSigner: { _, bytes in try mac.sign(bytes) }, trust: trust)
    try await engine.register(adapter: memory)
    try await engine.register(adapter: folders)
    var history: [String] = []
    for index in 0..<count {
      let operation = try op(entity: "old-\(index)", origin: old.deviceId)
      history.append(operation.opId)
      _ = try await commit([operation], as: old, on: server, then: mac)
    }
    _ = try await engine.pull()
    XCTAssertEqual(try store.heldRows().first?.packs, count)
    var peer: String?
    if peerPack {
      let operation = try op(entity: "from-the-macbook", origin: other.deviceId)
      peer = operation.opId
      _ = try await commit([operation], as: other, on: server, then: mac)
    }
    let key = try old.jwk(), oldDevice = old.deviceId
    let rememberKey: @Sendable () async throws -> Void = { await trust.remember(oldDevice, key: .init(key: key, registeredAt: 1, stoppedAt: 2_000)) }
    if remember { try await rememberKey() }
    await memory.slowDown(applyDelay)
    await engine.setScheduledSlice(slice)
    return (engine, store, server, memory, history, peer, rememberKey)
  }

  /// fix11 C14: with a real-size slice (2 s), a turn beside a send ends after ONE release pack once that send's answer
  /// is in; before, every turn ran out the whole slice (his Mac: 10-12 s between packs).
  func testFix11BesideASendATurnTakesOnePackNotASlice() async throws {
    let setup = try await fix11Engine(history: 60, applyDelay: .milliseconds(100), slice: 2, remember: false)
    let (engine, _, server, memory) = (setup.engine, setup.store, setup.server, setup.memory)
    var parts: [CloudOperation] = []
    for index in 0..<60 { parts.append(try fix10RealPart(index)) }
    for start in stride(from: 0, to: parts.count, by: 16) { _ = try await engine.enqueue(Array(parts[start..<min(parts.count, start + 16)])) }
    // Asked before the key is known: nothing released, a fetch is asked for; then the key arrives.
    _ = try await engine.releaseHeld(deviceIds: [secondMac])
    try await setup.rememberKey()
    let sending = Task { try await engine.flush() }
    var releasedWhenSent: Int?
    let deadline = Date().addingTimeInterval(60)
    while releasedWhenSent == nil, Date() < deadline {
      let own = try await server.changes(after: .zero, limit: 128).segments.filter { $0.deviceId == device }
      if own.reduce(0, { $0 + ($1.opCount ?? 0) }) >= parts.count { releasedWhenSent = await memory.count() }
      else { try await Task.sleep(for: .milliseconds(2)) }
    }
    _ = try await sending.value
    let released = try XCTUnwrap(releasedWhenSent, "all parts went up")
    let turns = await engine.debugIncomingTurnsBesideSend
    XCTAssertGreaterThan(turns, 0)
    XCTAssertLessThanOrEqual(released, 2 * turns + 1, "\(released) packs released in \(turns) turns beside the send (a slice is 20)")
  }

  /// fix11 D04: while a long release runs and nothing of his waits, a record from his other Mac still arrives in the
  /// same fetch; the release goes on in later turns, every pack once, in feed order.
  func testFix11OtherDevicesArriveWhileAReleaseRuns() async throws {
    let setup = try await fix11Engine(history: 40, applyDelay: .milliseconds(50), slice: 0.2, remember: true, peerPack: true)
    let (engine, store, memory) = (setup.engine, setup.store, setup.memory)
    _ = try await engine.debugPull(slice: 0.2)
    let first = await memory.order(), peer = try XCTUnwrap(setup.peer)
    XCTAssertTrue(first.contains(peer), "his other Mac's record arrived in the first fetch")
    XCTAssertFalse(try store.heldRows().isEmpty, "while the release still runs")
    var rounds = 0
    while try !store.heldRows().isEmpty, rounds < 40 { _ = try await engine.pull(); rounds += 1 }
    let applied = await memory.order()
    XCTAssertEqual(applied.filter { $0 != peer }, setup.history, "the retired registration's packs once, in feed order")
    XCTAssertEqual(applied.filter { $0 == peer }.count, 1)
  }

  /// fix11 D05: Sync now with a long release pending returns after about a slice, and his record is up before the
  /// release ends.
  func testFix11SyncNowSendsBeforeTheReleaseEnds() async throws {
    let setup = try await fix11Engine(history: 40, applyDelay: .milliseconds(50), slice: 0.2, remember: true)
    let (engine, store) = (setup.engine, setup.store)
    _ = try await engine.enqueue([op(entity: "mine", origin: device)])
    try await engine.syncNow()
    XCTAssertEqual(try store.queuedCount(), 0, "his record went up in Sync now")
    XCTAssertFalse(try store.heldRows().isEmpty, "Sync now did not wait for the whole release")
    var rounds = 0
    while try !store.heldRows().isEmpty, rounds < 40 { _ = try await engine.pull(); rounds += 1 }
    let applied = await setup.memory.order()
    XCTAssertEqual(applied, setup.history)
  }

  /// fix12: a one-time backlog's part (like the 25,400 key-file parts of 24 Dec, domain "project"): `bytes` of random data.
  private func fix12BacklogPart(_ index: Int, bytes: Int) throws -> CloudOperation {
    var chunk = Data(count: bytes)
    for offset in 0..<chunk.count { chunk[offset] = UInt8.random(in: 0...255) }
    let payload = CloudValue(.object([.init("part", .string(String(index))), .init("ciphertext", .string(chunk.base64EncodedString()))]))
    let id = UUID().uuidString.lowercased()
    return .init(v: 1, opId: id, originDevice: device, domain: "project", entityId: "backlog/part/\(index)", revision: id,
      parents: [], kind: .put, projectId: "fixture-project", source: .init(sourceId: "key-files", recordId: "backlog/part/\(index)"),
      createdAt: 1000, payload: payload, payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(payload)))
  }

  /// fix12 queue share: 1,000 parts of a one-time backlog queued BEFORE 100 project-file parts and three memory
  /// records. The memory goes first, project-file parts go in the very first send, a pack each in turn with the
  /// backlog, and they are all up long before the backlog is.
  func testFix12ProjectFilesShareTheSendWithABacklog() async throws {
    let mac = CloudSyncTestIdentity(deviceId: device, seed: 7)
    let server = try CloudSyncFixtureServer(root: scratch(), device: mac.deviceId)
    let store = try makeStore(scratch())
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1,
      brainDomains: ["brain/memory/i02", "project", "project-folders"],
      deviceSigner: { _, bytes in try mac.sign(bytes) }, trust: Fix10HistoryTrust(try CloudSyncFixtureTrust([mac])))
    for (domain, row) in [("brain/memory/i02", "I02"), ("project", "I01"), ("project-folders", "I26")] {
      try await engine.register(adapter: Fix10SlowOwner(domain: domain, row: row))
    }
    var backlog: [CloudOperation] = []
    for index in 0..<1_000 { backlog.append(try fix12BacklogPart(index, bytes: 8_000)) }
    for start in stride(from: 0, to: backlog.count, by: 128) { _ = try await engine.enqueue(Array(backlog[start..<min(backlog.count, start + 128)])) }
    var parts: [CloudOperation] = []
    for index in 0..<100 { parts.append(try fix10RealPart(index)) }
    for start in stride(from: 0, to: parts.count, by: 16) { _ = try await engine.enqueue(Array(parts[start..<min(parts.count, start + 16)])) }
    var memory: [CloudOperation] = []
    for index in 0..<3 {
      let base = try op(entity: "note-\(index)", origin: device)
      memory.append(.init(v: base.v, opId: base.opId, originDevice: device, domain: "brain/memory/i02", entityId: base.entityId,
        revision: base.revision, parents: [], kind: .put, projectId: base.projectId, source: base.source, createdAt: base.createdAt,
        payload: base.payload, payloadHash: base.payloadHash))
    }
    _ = try await engine.enqueue(memory)
    var sends = 0
    while try store.queuedCount() > 0, sends < 20 { _ = try await engine.flush(); sends += 1 }
    var order: [String] = [], after = CloudSequence.zero
    while true {
      let page = try await server.changes(after: after, limit: 128)
      for entry in page.segments where entry.deviceId == device { order.append(entry.domains?.first ?? "") }
      guard page.hasMore, let last = page.segments.last?.seq else { break }
      after = last
    }
    XCTAssertEqual(try store.queuedCount(), 0)
    XCTAssertEqual(order.first, "brain/memory/i02", "his memory goes first (C79/C91)")
    let firstParts = try XCTUnwrap(order.firstIndex(of: "project-folders")), lastParts = try XCTUnwrap(order.lastIndex(of: "project-folders"))
    let lastBacklog = try XCTUnwrap(order.lastIndex(of: "project"))
    XCTAssertLessThanOrEqual(firstParts, 2, "project-file parts in the very first packs: \(order.prefix(6))")
    XCTAssertLessThan(lastParts, lastBacklog, "the project files finished before the backlog")
    let backlogPacks = order.filter { $0 == "project" }.count, partPacks = order.filter { $0 == "project-folders" }.count
    let backlogBeforeLastParts = order[..<lastParts].filter { $0 == "project" }.count
    XCTAssertLessThanOrEqual(backlogBeforeLastParts, partPacks + 1, "a pack each in turn (\(backlogBeforeLastParts) backlog packs before the last of \(partPacks) part packs, of \(backlogPacks))")
  }

  /// (b) A busy answer (503 or 429) on one download waits for that download's own next try: the account is never
  /// paused, so a running send's next request still goes.
  func testFix10BusyDownloadRetriesItselfAndNeverPausesTheAccount() async throws {
    for (status, busy, succeeds) in [(503, 2, true), (429, 5, false)] {
      let root = try scratch(), run = root.lastPathComponent
      let store = try makeStore(root), budget = CloudSyncBudget(store: store)
      let config = URLSessionConfiguration.ephemeral
      config.protocolClasses = [Fix10BusyHTTP.self]; config.httpAdditionalHeaders = ["X-Fixture-Run": run]
      let endpoint = try CloudSyncEndpoint(base: URL(string: "https://busy.test/v1")!, environment: .test, objectHosts: ["busy.test"])
      let transport = try CloudSyncTransport(fixtureEndpoint: endpoint, auth: CloudSyncFixtureAuth(), signer: { _ in "" },
        store: store, budget: budget, fixtureSession: URLSession(configuration: config))
      Fix10BusyHTTP.plan(run, status: status, times: busy)
      let url = URL(string: "https://busy.test/v1/transfers/pack")!
      do {
        let bytes = try await transport.download(url, maximumBytes: 16)
        XCTAssertTrue(succeeds, "\(status): a download that stays busy fails after its own tries")
        XCTAssertEqual(bytes, Data([1, 2, 3]))
        XCTAssertEqual(Fix10BusyHTTP.count(run), busy + 1, "\(status): its own tries, then the bytes")
      } catch {
        XCTAssertFalse(succeeds, "\(status): \(error)")
        XCTAssertEqual(error as? CloudFailure, .unavailable)
        XCTAssertEqual(Fix10BusyHTTP.count(run), CloudSyncTransport.downloadTries, "\(status): no more than its own tries")
      }
      let state = try await budget.status()
      XCTAssertNil(state.blocked, "\(status): no block for the account")
      XCTAssertEqual(state.retryAt, 0, "\(status): no wait for the account")
      XCTAssertEqual(state.failures, 0, "\(status): not counted as an account failure")
      // The running send's next request is not refused on this Mac.
      try await budget.reserve(http: 1)
      await transport.stop()
    }
    XCTAssertEqual(CloudSyncTransport.downloadWait(attempt: 1, retryAfterSeconds: 120), 30_000, "Retry-After is capped")
    XCTAssertEqual(CloudSyncTransport.downloadWait(attempt: 2, retryAfterSeconds: nil), 1_000)
  }
}
