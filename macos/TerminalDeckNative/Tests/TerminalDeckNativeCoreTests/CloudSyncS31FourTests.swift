import Foundation
import XCTest
@testable import TerminalDeckNativeCore

/// A pretend service for several Macs of one account; it outlives every restart of an engine.
private actor S31Service {
  enum Way { case beside(Duration), oneAtATime(Duration), slowLine(bytesPerSecond: Double, Duration) }
  private(set) var packs: [(segment: CloudSegment, receipt: CloudReceipt, device: String)] = []
  private var known: [String: Int] = [:]
  private(set) var sentTwice = 0, refusals = 0
  private var way: Way
  /// How long a feed read and a download take.
  private let reads: Duration
  private var turnEnd: Task<Void, Never>?, lineFree = ContinuousClock.now
  /// The share of requests that go wrong: refused before anything is stored, answer lost, feed read or download failed.
  private var trouble = 0.0
  private var refusing = 0, refuseAll = false
  init(_ way: Way, reads: Duration = .zero) { self.way = way; self.reads = reads }
  func set(_ way: Way) { self.way = way }
  func set(trouble: Double, refusing: Int = 0) { self.trouble = trouble; self.refusing = refusing }
  func refuseEverything(_ on: Bool) { refuseAll = on }
  private func goesWrong() -> Bool { trouble > 0 && Double.random(in: 0..<1) < trouble }
  private func turn(_ time: Duration) async {
    let before = turnEnd
    let mine = Task { await before?.value; try? await Task.sleep(for: time) }
    turnEnd = mine
    await mine.value
  }
  func commit(_ segment: CloudSegment, device: String) async throws -> CloudReceipt {
    if trouble > 0 { try await Task.sleep(for: .milliseconds(Int.random(in: 0...12))) }
    switch way {
    case .beside(let time): try await Task.sleep(for: time)
    case .oneAtATime(let time): await turn(time)
    case .slowLine(let rate, let time):
      lineFree = max(.now, lineFree) + .seconds(Double(segment.ciphertext.utf8.count) / rate)
      try await Task.sleep(until: lineFree); try await Task.sleep(for: time)
    }
    if goesWrong() { throw CloudFailure.unavailable }
    let d = segment.descriptor
    if refuseAll || (refusing > 0 && d.opCount > 1 && known[d.segmentId] == nil) {
      refusing -= 1; refusals += 1
      throw CloudFailure.remote(.init(code: "unsupported_format", message: "Fixture refuses this pack for good.", retryable: false, requestId: d.requestId))
    }
    if let at = known[d.segmentId] { sentTwice += 1; XCTAssertEqual(packs[at].segment, segment); return packs[at].receipt }
    let seq = CloudSequence(UInt64(packs.count + 1))
    let receipt = CloudReceipt(segmentId: d.segmentId, seq: seq, headSeq: seq, receipt: .init(requestId: d.requestId, sha256: d.sha256, committedAt: 1000))
    known[d.segmentId] = packs.count
    packs.append((segment, receipt, device))
    if goesWrong() { throw CloudFailure.unavailable }
    return receipt
  }
  func changes(after: CloudSequence, limit: Int) async throws -> CloudChangePage {
    if case .oneAtATime(let time) = way { await turn(time) } else if reads > .zero { try await Task.sleep(for: reads) }
    if goesWrong() { throw CloudFailure.unavailable }
    let from = Int(after.rawValue)!, head = CloudSequence(UInt64(packs.count))
    let entries = packs.dropFirst(from).prefix(limit).map { pack -> CloudChangeEntry in
      let d = pack.segment.descriptor
      return .init(seq: pack.receipt.seq, storageClass: d.storageClass, segmentId: d.segmentId, requestId: d.requestId, purpose: d.purpose, domains: d.domains,
        keyEpoch: d.keyEpoch, sha256: d.sha256, bytes: d.bytes, opCount: d.opCount, format: d.format, signature: d.signature, deviceId: pack.device, createdAt: 1000,
        getUrl: URL(string: "https://cloud.test/v1/transfers/segments/" + d.segmentId)!, expiresAt: CloudSyncBytes.now() + 60_000)
    }
    return .init(segments: Array(entries), headSeq: head, nextAfter: entries.last?.seq ?? after, hasMore: from + entries.count < packs.count)
  }
  func download(_ url: URL) async throws -> Data {
    if reads > .zero { try await Task.sleep(for: reads) }
    if goesWrong() { throw CloudFailure.unavailable }
    guard let at = known[url.lastPathComponent] else { throw CloudFailure.invalidRequest }
    return try CloudSyncBytes.unbase64(packs[at].segment.ciphertext)
  }
}
/// One start of one Mac: its way to the service, with the app's own limits (two downloads; the pace per minute if asked).
private actor S31Road: CloudTransportPort, CloudSyncObjectIO, CloudSyncRegistrationPort {
  let service: S31Service, device: String
  private let pacer: CloudSyncTransferPacer?
  private var downloads = 0, waiting: [CheckedContinuation<Void, Never>] = [], stopped = false
  private(set) var underWay = 0, most = 0
  init(_ service: S31Service, _ device: String, paced: Bool = false) {
    self.service = service; self.device = device
    pacer = paced ? CloudSyncTransferPacer(perSecond: CloudSyncServicePace.sendsPerSecond) : nil
  }
  func backoff(milliseconds: Int64) async throws { try await Task.sleep(for: .milliseconds(max(1, milliseconds / 100))) }
  func currentDeviceId() -> String { device }
  func capabilities() -> CloudGate { .init(features: ["cloud"], storageEntitled: true, aiSubscriptionsEnabled: false) }
  func registerDevice(_ request: CloudDeviceRegistration) throws -> CloudDeviceRegistrationReceipt { throw CloudFailure.unavailable }
  func devices() -> CloudDeviceList { .init(devices: [], receiverDeviceId: nil) }
  func state() async throws -> CloudRemoteState { throw CloudFailure.unavailable }
  func commit(_ segment: CloudSegment) async throws -> CloudReceipt {
    guard !stopped else { throw CloudFailure.unavailable }
    try await pacer?.take()
    underWay += 1; most = max(most, underWay)
    defer { underWay -= 1 }
    return try await service.commit(segment, device: device)
  }
  func changes(after: CloudSequence, limit: Int) async throws -> CloudChangePage {
    guard !stopped else { throw CloudFailure.unavailable }
    return try await service.changes(after: after, limit: limit)
  }
  func download(_ url: URL, maximumBytes: Int) async throws -> Data {
    if downloads >= 2 { await withCheckedContinuation { waiting.append($0) } } else { downloads += 1 }
    defer { if waiting.isEmpty { downloads -= 1 } else { waiting.removeFirst().resume() } }
    return try await service.download(url)
  }
  func upload(_ bytes: Data, ticket: CloudBlobTicket) throws { throw CloudFailure.unavailable }
  func prepareBlobs(_ items: [CloudBlobUpload]) throws -> [CloudBlobTicket] { throw CloudFailure.unavailable }
  func finalizeBlobs(_ items: [CloudBlobFinalize]) throws -> [CloudBlobResult] { throw CloudFailure.unavailable }
  func readBlobs(ids: [String]) throws -> [CloudBlobDownload] { throw CloudFailure.unavailable }
  func publishCheckpoint(_ request: CloudCheckpointRequest) throws -> CloudCheckpointReceipt { throw CloudFailure.unavailable }
  func checkpoint() -> CloudCheckpoint? { nil }
  func verifyCheckpoint(id: String, inventoryDigest: String, counts: CloudCounts) -> [String] { [] }
  func applied(brainSeq: CloudSequence, secretsSeq: CloudSequence, checkpointId: String?) throws -> CloudAppliedReceipt { throw CloudFailure.unavailable }
  func takeLease(_ request: CloudLeaseRequest) throws -> CloudLease { throw CloudFailure.unavailable }
  func releaseLease(resourceId: String, generation: CloudSequence) {}
  func events() -> AsyncThrowingStream<CloudEvent, Error> { AsyncThrowingStream { $0.finish() } }
  func stop() { stopped = true }
}
/// Answers everything with 503 after a moment, as an outage does.
private final class S31OutageHTTP: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "outage.test" }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(Int.random(in: 40...120))) { [self] in
      client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: [:])!, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
    }
  }
  override func stopLoading() {}
}

extension CloudSyncTests {
  private var s31Other: CloudSyncTestIdentity { CloudSyncTestIdentity(deviceId: thirdMac, seed: 9) }
  private func s31Start(_ root: URL, _ service: S31Service, _ mac: CloudSyncTestIdentity, _ owner: S31Owner = .init(), uploads: Int?, paced: Bool = false,
                        fault: @escaping CloudSyncFault = { _ in }) async throws -> (CloudSyncEngine, CloudSyncStore, S31Road) {
    let store = try makeStore(root), road = S31Road(service, mac.deviceId, paced: paced)
    let engine = try CloudSyncEngine(store: store, transport: road, objects: road, content: makeContent(), budget: CloudSyncBudget(store: store), subject: subject,
      deviceId: mac.deviceId, epoch: 1, brainDomains: ["project-folders"], deviceSigner: { _, bytes in try mac.sign(bytes) },
      trust: try CloudSyncFixtureTrust([s31Mac, s31Other]), fault: fault)
    try await engine.register(adapter: owner)
    if let uploads { await engine.setUploadsUnderWay(uploads) }
    return (engine, store, road)
  }
  private func s31Pieces(_ service: S31Service, of device: String) async throws -> [CloudOperation] {
    var out: [CloudOperation] = []
    for pack in await service.packs where pack.device == device {
      let envelope = try JSONDecoder().decode(CloudContentEnvelope.self, from: CloudSyncBytes.unbase64(pack.segment.ciphertext))
      out += try CloudSyncPack.decode(try await makeContent().open(envelope))
    }
    return out
  }

  // MARK: how many

  /// What a service answers with `n` under way, asked for as long as the count needs.
  private func s31Count(_ count: inout CloudSyncUploadCount, answers: Int, _ time: (Int) -> Double) -> [Int] {
    (0..<answers).map { _ in
      let now = count.allowed
      count.answered(after: time(now) * Double.random(in: 0.92...1.08), underWay: now)
      return now
    }
  }
  func testS31TheNumberOfUploadsFollowsWhatHelps() {
    var count = CloudSyncUploadCount()
    XCTAssertEqual(count.allowed, 2)
    // Beside each other: four after two rounds, and it stays.
    var seen = s31Count(&count, answers: 400) { _ in 0.5 }
    XCTAssertEqual(seen.firstIndex(of: 4), 2 * CloudSyncUploadCount.round)
    XCTAssertEqual(Set(seen.dropFirst(16)), [4], "never more, never back without a reason")
    // The service now takes one at a time: back to two, and only now and then a try of three.
    seen = s31Count(&count, answers: 60) { 1.9 * Double($0) }
    XCTAssertEqual(seen.last, 2)
    XCTAssertEqual(seen.firstIndex(of: 2), 2 * CloudSyncUploadCount.round)
    seen = s31Count(&count, answers: 2_000) { 1.9 * Double($0) }
    XCTAssertFalse(seen.contains(4))
    XCTAssertLessThan(seen.filter { $0 == 3 }.count, 100, "one more is tried after more and more answers")
    // And again beside each other: found by itself, without a restart.
    seen = s31Count(&count, answers: 600) { _ in 0.5 }
    XCTAssertEqual(seen.last, 4)
    // An outage starts from two; a slow answer among good ones changes nothing.
    count.failed()
    XCTAssertEqual(count.allowed, 2)
    var each = 0
    seen = s31Count(&count, answers: 200) { _ in each += 1; return each % 5 == 0 ? 6 : 0.5 }
    XCTAssertEqual(seen.last, 4)
    // This Mac's own pace: the third upload only waits for its turn.
    count = .init()
    seen = s31Count(&count, answers: 60) { max(0.5, Double($0) / CloudSyncServicePace.sendsPerSecond) }
    XCTAssertEqual(seen.last, 2)
    count = .init(fixed: 1)
    XCTAssertEqual(Set(s31Count(&count, answers: 100) { _ in 0.5 }), [1])
  }
  /// The same in the engine, with the answers of a pretend service.
  func testS31TheSendGoesUpToFourAndBackToTwo() async throws {
    let service = S31Service(.beside(.milliseconds(50)))
    let (engine, store, road) = try await s31Start(scratch(), service, s31Mac, uploads: nil)
    await engine.setBrainPackPlainCap(6_000)
    func send(_ files: String) async throws -> TimeInterval {
      _ = try await engine.enqueue(try (0..<240).map { try s31Piece("\(files)-\($0)", 0, version: "1") })
      let began = Date(); _ = try await engine.flush()
      XCTAssertEqual(try store.queuedCount(), 0)
      return Date().timeIntervalSince(began)
    }
    let fast = try await send("a")
    var allowed = await engine.uploadsAllowed, most = await road.most
    XCTAssertEqual(allowed, 4); XCTAssertEqual(most, 4)
    XCTAssertLessThan(fast, 60 * 0.05 * 0.6, "60 packs of 50 ms in \(fast) s")
    await service.set(.oneAtATime(.milliseconds(25)))
    _ = try await send("b")
    allowed = await engine.uploadsAllowed; most = await road.most
    XCTAssertLessThanOrEqual(allowed, 3); XCTAssertEqual(most, 4)
  }

  // MARK: one outage, one refusal

  func testS31UploadsThatFailInTheSameOutageAreOneFailure() async throws {
    let store = try makeStore(scratch()), budget = CloudSyncBudget(store: store)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [S31OutageHTTP.self]
    let transport = try CloudSyncTransport(fixtureEndpoint: try CloudSyncEndpoint(base: URL(string: "https://outage.test/v1")!, environment: .test, objectHosts: ["outage.test"]),
      auth: CloudSyncFixtureAuth(), signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, store: store, budget: budget, fixtureSession: URLSession(configuration: config))
    for outage in 1...2 {
      await withTaskGroup(of: Void.self) { group in
        for _ in 0..<4 { group.addTask { do { _ = try await transport.changes(after: .zero, limit: 1); XCTFail("answered") } catch {} } }
      }
      let state = try await budget.status()
      XCTAssertEqual(state.failures, outage, "four requests under way, one outage")
      XCTAssertNil(state.blocked)
      XCTAssertLessThanOrEqual(state.retryAt - CloudSyncBytes.now(), outage == 1 ? 1_500 : 2_500)
      try await Task.sleep(for: .milliseconds(Int(max(0, state.retryAt - CloudSyncBytes.now())) + 20))
    }
    // The longest wait any of them was told stays, and a success in between does not make the next one a new outage.
    let sent = DispatchTime.now().uptimeNanoseconds, now = CloudSyncBytes.now()
    let later = CloudFailure.remote(.init(code: "rate_limited", message: "Fixture.", retryable: true, requestId: UUID().uuidString.lowercased()))
    try await budget.failed(later, httpStatus: 429, retryAfter: now + 30_000, sentAt: sent)
    try await budget.failed(CloudFailure.unavailable, sentAt: sent)
    var state = try await budget.status()
    XCTAssertEqual(state.failures, 3); XCTAssertEqual(state.retryAt, now + 30_000); XCTAssertEqual(state.blocked, "rate")
    try await budget.succeeded()
    try await budget.failed(CloudFailure.unavailable, sentAt: sent)
    state = try await budget.status()
    XCTAssertEqual(state.failures, 1)
    // A definite answer of one of them is never lost in the count.
    try await budget.failed(CloudFailure.remote(.init(code: "device_revoked", message: "Fixture.", retryable: false, requestId: UUID().uuidString.lowercased())), httpStatus: 403, sentAt: sent)
    state = try await budget.status()
    XCTAssertEqual(state.blocked, "auth")
  }
  func testS31RefusalsBesideEachOtherRaiseTheTimedStopOnce() async throws {
    let service = S31Service(.beside(.milliseconds(20)))
    let (engine, store, _) = try await s31Start(scratch(), service, s31Mac, uploads: 4)
    await engine.setBrainPackPlainCap(6_000)
    let pieces = try (0..<80).map { try s31Piece("file-\($0)", 0, version: "1") }
    _ = try await engine.enqueue(pieces)
    await service.refuseEverything(true)
    for stop in 1...3 {
      do { _ = try await engine.flush(); XCTFail("the service refuses everything") } catch {}
      XCTAssertEqual(try store.value("sendStopStreak") as Int?, stop, "one stop for all refusals beside each other")
      let until: Int64 = try XCTUnwrap(store.value("sendStoppedUntil"))
      XCTAssertLessThanOrEqual(until - CloudSyncBytes.now(), Int64(60_000) << (stop - 1))
      XCTAssertEqual(try store.queuedCount(), pieces.count, "nothing is parked, everything waits")
      try store.set("sendStoppedUntil", Int64(0))
    }
    await service.refuseEverything(false)
    _ = try await engine.flush()
    XCTAssertEqual(try store.queuedCount(), 0)
    let feed = try await s31Pieces(service, of: device)
    XCTAssertEqual(feed.map(\.opId).sorted(), pieces.map(\.opId).sorted(), "every piece once")
    XCTAssertNil(try store.value("sendStopStreak") as Int?)
  }

  // MARK: the service's requests per minute

  /// A pack is a "send": 240 a minute for each device (RATE_PER_MINUTE in user.ts). Four uploads side by side share this
  /// Mac's one pace: never more than 180 in any minute, spread evenly, so there is no stop and go.
  func testS31FourUploadsStayBelowTheServicesPacksPerMinute() async throws {
    final class Clock: @unchecked Sendable { private let lock = NSLock(); private var time = Date(timeIntervalSince1970: 0)
      var now: Date { lock.withLock { time } }
      func set(_ date: Date) { lock.withLock { time = max(time, date) } } }
    let clock = Clock(), pacer = CloudSyncTransferPacer(perSecond: CloudSyncServicePace.sendsPerSecond, now: { clock.now }, sleep: { _ in })
    var free = [Date](repeating: clock.now, count: 4), left: [Date] = []
    for _ in 0..<1_000 {                                              // each of the four sends again 0.5 s after its last pack left
      let next = free.indices.min { free[$0] < free[$1] }!
      clock.set(free[next])
      let sent = clock.now.addingTimeInterval(try await pacer.take())
      left.append(sent); free[next] = sent.addingTimeInterval(0.5)
    }
    for start in left.indices { XCTAssertLessThanOrEqual(left[start...].prefix { $0 < left[start].addingTimeInterval(60) }.count, 181) }
    let gaps = zip(left.dropFirst(), left).map { $0.timeIntervalSince($1) }
    XCTAssertLessThan(gaps.max()!, 0.34, "evenly, never a pause")
    XCTAssertLessThanOrEqual(CloudSyncServicePace.sendsPerSecond * 60, Double(CloudSyncServicePace.serviceSendsPerMinute) * 0.75)
  }

  // MARK: chaos

  /// 25 rounds with four under way: packs overtake each other, answers are lost, uploads, feed reads and downloads fail, a
  /// pack is refused, this Mac is stopped in the middle and started again, and a second Mac sends its own packs in between.
  func testS31ChaosWithFourUploads() async throws {
    var stops = 0, again = 0, failures = 0, refusals = 0, overtaken = 0
    for round in 0..<25 {
      let service = S31Service(.beside(.milliseconds(3)), reads: .milliseconds(2)), root = try scratch(), owner = S31Owner(), otherOwner = S31Owner()
      await service.set(trouble: 0.08, refusing: round % 3 == 0 ? 2 : 0)
      var pieces: [CloudOperation] = []
      for version in 0..<5 {
        pieces += try (0..<6).map { try s31Piece("big", $0, version: "\(version)") }
        pieces += try (0..<14).map { try s31Piece("small-\(version)-\($0)", 0, version: "1") }
        if version % 2 == 1 { pieces.append(try s31Piece("big", 0, version: "\(version)", kind: .archive)) }
      }
      let theirs = try (0..<40).map { index in
        let piece = try s31Piece("theirs-\(index)", 0, version: "1")
        return CloudOperation(v: 1, opId: piece.opId, originDevice: thirdMac, domain: piece.domain, entityId: piece.entityId, revision: piece.revision, parents: [], kind: .put,
          projectId: piece.projectId, source: piece.source, createdAt: 1000, payload: piece.payload, payloadHash: piece.payloadHash)
      }
      let (other, otherStore, _) = try await s31Start(scratch(), service, s31Other, otherOwner, uploads: 4)
      await other.setBrainPackPlainCap(6_000)
      _ = try await other.enqueue(theirs)
      let second = Task { () -> Int in
        var failed = 0
        for _ in 0..<400 where try otherStore.queuedCount() > 0 { do { _ = try await other.flush() } catch { failed += 1 }; try store0(otherStore) }
        return failed
      }
      var starts = 0, unsent = pieces[...]
      var (engine, store, road) = try await s31Start(root, service, s31Mac, owner, uploads: 4)
      await engine.setBrainPackPlainCap(6_000)
      while true {
        if !unsent.isEmpty { _ = try await engine.enqueue(Array(unsent.prefix(35))); unsent = unsent.dropFirst(35) }
        guard try !unsent.isEmpty || store.queuedCount() > 0 else { break }
        let running = engine, sending = Task { try await running.flush() }
        if starts < 6, Bool.random() {
          try await Task.sleep(for: .milliseconds(Int.random(in: 1...45)))
          starts += 1; stops += 1
          if Bool.random() { sending.cancel() }                        // a sign-out or a quit; the other half: the line is cut
          await engine.stop()
          _ = await sending.result
          (engine, store, road) = try await s31Start(root, service, s31Mac, owner, uploads: 4)
          await engine.setBrainPackPlainCap(6_000)
        } else {
          do { _ = try await sending.value } catch { failures += 1 }
          try store0(store)
        }
      }
      failures += try await second.value
      await service.set(trouble: 0)
      for one in [engine, other] { for _ in 0..<3 { _ = try await one.pull(); _ = try await one.flush() } }
      let feed = try await s31Pieces(service, of: device), otherFeed = try await s31Pieces(service, of: thirdMac)
      XCTAssertEqual(feed.map(\.opId).sorted(), pieces.map(\.opId).sorted(), "round \(round): every piece once")
      XCTAssertEqual(otherFeed.map(\.opId).sorted(), theirs.map(\.opId).sorted(), "round \(round): every piece of the second Mac once")
      if feed.map(\.opId) != pieces.map(\.opId) { overtaken += 1 }
      func versions(_ list: [CloudOperation]) -> [String] {
        var out: [String] = []
        for op in list where op.source.recordId == "big" {
          let name = (op.kind == .put ? "" : "removed ") + (op.source.rawHash ?? "")
          if out.last != name { out.append(name) }
        }
        return out
      }
      XCTAssertEqual(versions(feed), versions(pieces), "round \(round): the file's versions and removals in order")
      for entity in Set(pieces.map(\.entityId)) { XCTAssertEqual(feed.filter { $0.entityId == entity }.map(\.opId), pieces.filter { $0.entityId == entity }.map(\.opId), entity) }
      XCTAssertEqual(try store.queuedCount(), 0); XCTAssertEqual(try store.kindWaitingCount(), 0)
      XCTAssertEqual(try store.rows("SELECT 1 FROM outbox WHERE state<>'acknowledged'").count, 0, "round \(round): nothing parked")
      XCTAssertEqual(try store.rows("SELECT 1 FROM metadata WHERE CAST(key AS TEXT) LIKE 'sent-overlapping:%'").count, 0, "round \(round): no pack left on its way")
      let taken = await owner.order(), otherTaken = await otherOwner.order()
      XCTAssertEqual(taken, otherFeed.map(\.opId), "round \(round): the second Mac's pieces arrived here once, in order, and none of its own")
      XCTAssertEqual(otherTaken, feed.map(\.opId), "round \(round): the second Mac has every piece once, in order")
      let most = await road.most
      XCTAssertLessThanOrEqual(most, 4)
      again += await service.sentTwice; refusals += await service.refusals
      await engine.stop(); await other.stop()
    }
    print("S31 chaos: 25 rounds, \(stops) stops, \(failures) failed sends, \(again) packs asked again under their own id, \(refusals) refused, order changed between files in \(overtaken) rounds")
    XCTAssertGreaterThan(stops, 10); XCTAssertGreaterThan(failures, 10); XCTAssertGreaterThan(again, 5); XCTAssertGreaterThan(overtaken, 5)
  }
  /// The waits after a refusal are over at once.
  private func store0(_ store: CloudSyncStore) throws {
    try store.execute("DELETE FROM metadata WHERE key=?", [Data("sendStoppedUntil".utf8)])
    try store.execute("UPDATE parked_sends SET nextAt=0")
  }

  // MARK: measured (TD_S31_MEASURE=all, or a part of one name)

  /// MB per hour of 32 KB file pieces with 1, 2 and up to 4 uploads, and processor seconds per 100 MB. Real times, real pace.
  func testS31MeasuredMegabytesPerHour() async throws {
    guard let asked = ProcessInfo.processInfo.environment["TD_S31_MEASURE"] else { throw XCTSkip("measured by hand") }
    func cpu() -> Double {
      var use = rusage(); getrusage(RUSAGE_SELF, &use)
      return Double(use.ru_utime.tv_sec + use.ru_stime.tv_sec) + Double(use.ru_utime.tv_usec + use.ru_stime.tv_usec) / 1e6
    }
    // Side by side in 0.5 s, two uploads already reach this Mac's own pace (180 packs a minute); a longer way there needs more.
    let ways: [(String, S31Service.Way, Int, Bool)] = [("side by side, 0.5 s", .beside(.milliseconds(500)), 600, true),
      ("side by side, 0.5 s, without the pace", .beside(.milliseconds(500)), 1_000, false), ("side by side, 1.2 s", .beside(.milliseconds(1_200)), 500, true),
      ("processor, 0.1 s", .beside(.milliseconds(100)), 1_000, false),
      ("one at a time, 0.5 s", .oneAtATime(.milliseconds(500)), 400, true), ("slow line, 200 KB/s", .slowLine(bytesPerSecond: 200_000, .milliseconds(500)), 200, true)]
    for (name, way, count, paced) in ways where asked == "all" || name.contains(asked) {
      for uploads in [1, 2, nil] as [Int?] {
        let service = S31Service(way, reads: .milliseconds(250))
        let (engine, store, road) = try await s31Start(scratch(), service, s31Mac, uploads: uploads, paced: paced)
        if let uploads { await engine.setPacksInFlight(uploads == 1 ? 3 : 6) }
        let number = uploads == 1 ? count / 2 : count
        for start in stride(from: 0, to: number, by: 50) { _ = try await engine.enqueue(try (start..<start + 50).map { try s31Piece("file-\($0)", 0, version: "1", bytes: 32_768) }) }
        let began = Date(), before = cpu()
        while try store.queuedCount() > 0 { _ = try await engine.flush() }
        let took = Date().timeIntervalSince(began), used = cpu() - before, megabytes = Double(number) * 32_768 / 1e6
        let most = await road.most, packs = await service.packs.count, allowed = await engine.uploadsAllowed
        print(String(format: "S31 measured | %@ | %@ | %.0f MB/h | %.2f s per pack | cpu %.1f s per 100 MB | most %d, now %d, %d packs", name,
          uploads.map { "\($0)" } ?? "up to 4", megabytes / took * 3600, took / Double(packs), used / megabytes * 100, most, allowed, packs))
        await engine.stop()
      }
    }
  }
}
