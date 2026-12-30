import XCTest
@testable import TerminalDeckNativeCore

final class ArrivalSenderTests: XCTestCase, @unchecked Sendable {
  private static let account = "33333333-3333-4333-8333-333333333333"
  private static let device = "22222222-2222-4222-8222-222222222222"

  private func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-sender-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return root.resolvingSymlinksInPath()
  }
  private func descriptor(parts count: Int = 1, bytes: UInt8 = 7) throws -> (ArrivalDescriptor, [Data]) {
    let data = (1...count).map { n in Data(repeating: bytes, count: n < count ? CloudArrivalWire.minimumMultipartBytes : 128) }
    let parts = try data.enumerated().map { index, data in
      ArrivalPart(n: index + 1, bytes: try ArrivalCounter(Int64(data.count)), sha256: CloudSecretsCrypto.hash(data),
        nonce: CloudSecretsCrypto.encode(Data(repeating: UInt8(index), count: 12)), plainBytes: try ArrivalCounter(Int64(data.count - 16)))
    }
    let descriptor = ArrivalDescriptor(format: CloudArrivalWire.bundleFormat, bundleId: UUID().uuidString.lowercased(),
      projectId: nil, kind: "memory", storageClass: .brain, keyEpoch: 1, createdBy: Self.device, createdAt: 1,
      plainBytes: try ArrivalCounter(parts.reduce(0) { $0 + $1.plainBytes.value }),
      cipherBytes: try ArrivalCounter(parts.reduce(0) { $0 + $1.bytes.value }), parts: parts,
      manifestSha256: String(repeating: "a", count: 64), signature: CloudSecretsCrypto.encode(Data(repeating: 0, count: 64)))
    return (descriptor, data)
  }
  private func stage(_ fixture: (ArrivalDescriptor, [Data]), journal: CloudArrivalJournal) async throws {
    for (part, data) in zip(fixture.0.parts, fixture.1) { try await journal.stage(bundleId: fixture.0.bundleId, part: part, ciphertext: data) }
  }
  private func sender(_ journal: CloudArrivalJournal, _ service: SenderService,
    sleep: @escaping CloudArrivalSender.Sleep = { _ in }) throws -> CloudArrivalSender {
    try .init(account: Self.account, journal: journal, transport: service.port(), pump: ArrivalTransferPump(), sleep: sleep, clock: { 100 })
  }

  func testClosedLidCrashAndLostAcknowledgementResumeOnlyMissingParts() async throws {
    let root = try scratch()
    let journal = CloudArrivalJournal(directory: root)
    let fixture = try descriptor(parts: 3)
    try await stage(fixture, journal: journal)
    let service = SenderService()
    await service.breakAfterFirstPart()
    let first = try sender(journal, service, sleep: { _ in throw CancellationError() })
    do {
      _ = try await first.send(descriptor: fixture.0, priority: .archive)
      XCTFail("Expected suspension")
    }
    catch is CancellationError {} catch { XCTFail("Unexpected failure: \(type(of: error))") }
    let before = await service.counts(fixture.0.bundleId)
    XCTAssertEqual(before.stored, 1)
    await service.restoreConnection()
    // A new journal and sender have no in-memory receipts, tickets or tasks from the interrupted process.
    let recovered = CloudArrivalJournal(directory: root)
    let second = try sender(recovered, service)
    _ = try await second.resume(bundleId: fixture.0.bundleId)
    let after = await service.counts(fixture.0.bundleId)
    XCTAssertEqual(after.puts[1], 1)
    XCTAssertEqual(after.stored, 3)
    XCTAssertEqual(after.status, 1)
    XCTAssertEqual(after.starts, 1)
    let record = try await recovered.record(bundleId: fixture.0.bundleId, account: Self.account)
    XCTAssertEqual(record.state, "committed")
    XCTAssertTrue(record.parts.allSatisfy { $0.receipt != nil })
  }

  func testStartIdReplayAfterLostAckUsesSameRequestAndSealedBytes() async throws {
    let root = try scratch()
    let journal = CloudArrivalJournal(directory: root)
    let fixture = try descriptor()
    try await stage(fixture, journal: journal)
    let service = SenderService()
    await service.loseStartAck()
    let first = try sender(journal, service, sleep: { _ in throw CancellationError() })
    do {
      _ = try await first.send(descriptor: fixture.0, priority: .firstUse)
      XCTFail("Expected interruption")
    }
    catch is CancellationError {}
    let old = try await journal.record(bundleId: fixture.0.bundleId, account: Self.account)
    let bytes = try await journal.read(bundleId: fixture.0.bundleId, part: fixture.0.parts[0])
    XCTAssertEqual(bytes, fixture.1[0])
    let second = try sender(CloudArrivalJournal(directory: root), service)
    let receipt = try await second.send(descriptor: fixture.0, priority: .firstUse)
    let same = try await second.send(descriptor: fixture.0, priority: .firstUse)
    XCTAssertEqual(receipt, same)
    let requests = await service.startRequests(fixture.0.bundleId)
    XCTAssertEqual(requests, [old.startRequestId, old.startRequestId])
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(fixture.0.bundleId).appendingPathComponent("part-1.sealed").path))
    let counts = await service.counts(fixture.0.bundleId)
    XCTAssertEqual(counts.starts, 1)
    XCTAssertEqual(counts.puts[1], 1)
  }

  func test429And503RespectRetryAfterWithoutOutsidePolling() async throws {
    let journal = CloudArrivalJournal(directory: try scratch())
    let fixture = try descriptor()
    try await stage(fixture, journal: journal)
    let service = SenderService()
    await service.failStarts([429, 503])
    let delays = SenderValues<Int64>()
    let sender = try sender(journal, service, sleep: { await delays.append($0) })
    _ = try await sender.send(descriptor: fixture.0, priority: .smallFiles)
    let values = await delays.values
    XCTAssertEqual(values, [7_000, 7_000])
    let counts = await service.counts(fixture.0.bundleId)
    XCTAssertEqual(counts.status, 0)
    XCTAssertEqual(counts.stored, 1)
  }

  func testFinishLostAckRecoversCommittedReceiptWithoutReuploadOrDownload() async throws {
    let root = try scratch()
    let journal = CloudArrivalJournal(directory: root)
    let fixture = try descriptor()
    try await stage(fixture, journal: journal)
    let service = SenderService()
    await service.loseFinishAck()
    let sender = try sender(journal, service)
    let receipt = try await sender.send(descriptor: fixture.0, priority: .code)
    XCTAssertEqual(receipt.bundleId, fixture.0.bundleId)
    let counts = await service.counts(fixture.0.bundleId)
    XCTAssertEqual(counts.finishes, 1)
    XCTAssertEqual(counts.puts[1], 1)
    XCTAssertEqual(counts.status, 1)
    // The only injected service surface is ArrivalSenderTransport: no download function exists.
    let record = try await journal.record(bundleId: fixture.0.bundleId, account: Self.account)
    XCTAssertEqual(record.receipt, receipt)
  }

  func testExpiredUploadRequeuesOnlyOneUncommittedObject() async throws {
    let root = try scratch()
    let journal = CloudArrivalJournal(directory: root)
    let good = try descriptor()
    let expired = try descriptor()
    try await stage(good, journal: journal)
    try await stage(expired, journal: journal)
    let service = SenderService()
    let first = try sender(journal, service)
    let committed = try await first.send(descriptor: good.0, priority: .firstUse)
    _ = try await journal.save(account: Self.account, descriptor: expired.0, priority: .archive)
    var record = try await journal.record(bundleId: expired.0.bundleId, account: Self.account)
    let started = try await service.start(.init(requestId: record.startRequestId, descriptor: expired.0))
    record.uploadId = started.uploadId
    record.state = "open"
    try await journal.update(record)
    // The service can remember a finish id before a transient failure leaves the attempt open.
    await service.rememberFinish(expired.0.bundleId, requestId: record.finishRequestId)
    await service.expire(expired.0.bundleId)
    let second = try sender(CloudArrivalJournal(directory: root), service)
    _ = try await second.resume(bundleId: expired.0.bundleId)
    let untouched = try await second.resume(bundleId: good.0.bundleId)
    XCTAssertEqual(untouched, committed)
    let a = await service.counts(good.0.bundleId)
    let b = await service.counts(expired.0.bundleId)
    XCTAssertEqual(a.starts, 1)
    XCTAssertEqual(a.puts[1], 1)
    XCTAssertEqual(b.starts, 2)
    let requests = await service.startRequests(expired.0.bundleId)
    XCTAssertEqual(Set(requests).count, 2)
    let final = try await journal.record(bundleId: expired.0.bundleId, account: Self.account)
    XCTAssertEqual(final.descriptor, expired.0)
    XCTAssertNotEqual(final.uploadId, started.uploadId)
    XCTAssertNotEqual(final.finishRequestId, record.finishRequestId)
  }

  func testP0PreemptsLargeArchiveAndSharesEightSlotsWithDownloads() async throws {
    let pump = ArrivalTransferPump()
    let gate = SenderGate()
    let archive = (0..<8).map { index in Task { try await pump.withSlot(priority: .archive) { await gate.enter("archive-\(index)") } } }
    await gate.waitFor(6)
    let firstUse = (0..<2).map { index in Task { try await pump.withSlot(priority: .firstUse) { await gate.enter("p0-\(index)") } } }
    await gate.waitFor(8)
    let initial = await gate.labels
    XCTAssertEqual(initial.filter { $0.hasPrefix("archive") }.count, 6)
    XCTAssertEqual(initial.filter { $0.hasPrefix("p0") }.count, 2)
    // Receiver can use this same pump. No ninth transfer can enter.
    let download = Task { try await pump.withSlot(priority: .smallFiles) { await gate.enter("download") } }
    await gate.open()
    for task in archive + firstUse { try await task.value }
    try await download.value
    let all = await gate.labels
    XCTAssertEqual(all.count, 11)
    let peak = await gate.peak
    XCTAssertLessThanOrEqual(peak, 8)
  }

  func testPartsCutByTheirTimeHalveHowManyRunAtOnce() async throws {
    let pump = ArrivalTransferPump()
    do {
      try await pump.withSlot(priority: .firstUse) { throw URLError(.timedOut) }
      XCTFail("Expected the cut")
    } catch let error as URLError { XCTAssertEqual(error.code, .timedOut) }
    let gate = SenderGate()
    let tasks = (0..<8).map { index in Task { try await pump.withSlot(priority: .firstUse) { await gate.enter("part-\(index)") } } }
    await gate.waitFor(4)
    try await Task.sleep(for: .milliseconds(50))
    let together = await gate.labels.count
    XCTAssertEqual(together, 4)
    await gate.open()
    for task in tasks { try await task.value }
    let all = await gate.labels.count
    XCTAssertEqual(all, 8)
  }

  func testCancelledTransferDoesNotLeakSlot() async throws {
    let pump = ArrivalTransferPump()
    let gate = SenderGate()
    let active = (0..<6).map { _ in Task { try await pump.withSlot(priority: .archive) { await gate.enter("held") } } }
    await gate.waitFor(6)
    let queued = Task { try await pump.withSlot(priority: .archive) { await gate.enter("cancelled") } }
    queued.cancel()
    do {
      try await queued.value
      XCTFail("Expected cancellation") } catch is CancellationError {
    }
    await gate.open()
    for task in active { try await task.value }
    try await pump.withSlot(priority: .archive) { await gate.enter("next") }
    let labels = await gate.labels
    XCTAssertFalse(labels.contains("cancelled"))
    XCTAssertTrue(labels.contains("next"))
  }

  func testTenSecondEventWindowCoalescesChangesAndDoesNotPoll() async throws {
    let clock = SenderClock()
    let delivered = expectation(description: "one event batch")
    let values = SenderValues<Set<ArrivalSourceChange>>()
    let coalescer = ArrivalEventCoalescer(sleep: { try await clock.sleep($0) }, deliver: {
      await values.append($0)
      delivered.fulfill()
    })
    let a = ArrivalSourceChange(projectId: "project", kind: "memory")
    let b = ArrivalSourceChange(projectId: "project", kind: "code")
    await coalescer.changed(a)
    await coalescer.changed(a)
    await coalescer.changed(b)
    await clock.waitForSleep()
    let waits = await clock.delays
    XCTAssertEqual(waits, [10_000])
    await clock.wake()
    await fulfillment(of: [delivered], timeout: 2)
    let batches = await values.values
    XCTAssertEqual(batches, [Set([a, b])])
    await coalescer.cancel()
  }

  func testJournalRejectsDifferentBytesIdentityAndCorruptReceipt() async throws {
    let root = try scratch()
    let journal = CloudArrivalJournal(directory: root)
    let fixture = try descriptor()
    try await stage(fixture, journal: journal)
    _ = try await journal.save(account: Self.account, descriptor: fixture.0, priority: .code)
    do {
      try await journal.retire(bundleId: fixture.0.bundleId, account: Self.account)
      XCTFail("Uncommitted retry bytes reclaimed")
    } catch ArrivalFailure.invalidLayout {}
    do {
      try await journal.stage(bundleId: fixture.0.bundleId, part: fixture.0.parts[0], ciphertext: Data(repeating: 9, count: 128))
      XCTFail("Changed sealed bytes accepted")
    } catch ArrivalFailure.checksumMismatch {}
    do {
      _ = try await journal.record(bundleId: fixture.0.bundleId, account: Self.device)
      XCTFail("Another account accepted")
    } catch ArrivalFailure.identityMismatch {}
    var value = try await journal.record(bundleId: fixture.0.bundleId, account: Self.account)
    value.uploadId = UUID().uuidString.lowercased()
    value.parts[0].receipt = .init(n: 1, bytes: fixture.0.parts[0].bytes, sha256: String(repeating: "b", count: 64), etag: "opaque", storedAt: 1)
    do {
      try await journal.update(value)
      XCTFail("Wrong receipt accepted") } catch ArrivalFailure.checksumMismatch {
    }
    let restored = try await journal.recover(account: Self.account)
    XCTAssertEqual(restored.count, 1)
    XCTAssertNil(restored[0].parts[0].receipt)
    let encoded = try CloudArrivalWire.encode(fixture.0)
    let changed = try CloudArrivalWire.decode(ArrivalDescriptor.self, from: Data(String(decoding: encoded, as: UTF8.self)
      .replacingOccurrences(of: "\"kind\":\"memory\"", with: "\"kind\":\"code\"").utf8))
    do {
      _ = try await journal.save(account: Self.account, descriptor: changed, priority: .code)
      XCTFail("Same id with a different descriptor accepted")
    } catch ArrivalFailure.checksumMismatch {}
    let directory = root.appendingPathComponent(fixture.0.bundleId)
    let sealed = directory.appendingPathComponent("part-1.sealed")
    let attributes = try FileManager.default.attributesOfItem(atPath: sealed.path)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    try Data(repeating: 9, count: 128).write(to: sealed)
    do {
      _ = try await journal.read(bundleId: fixture.0.bundleId, part: fixture.0.parts[0])
      XCTFail("Corrupt persisted ciphertext accepted")
    } catch ArrivalFailure.checksumMismatch {}
  }

  func testPaginatedStatusRestoresReceiptsWithoutReadingCompletedPayload() async throws {
    let root = try scratch()
    let journal = CloudArrivalJournal(directory: root)
    let fixture = try descriptor(parts: 3)
    try await stage(fixture, journal: journal)
    var record = try await journal.save(account: Self.account, descriptor: fixture.0, priority: .archive)
    let service = SenderService()
    await service.paginate(1)
    let response = try await service.start(.init(requestId: record.startRequestId, descriptor: fixture.0))
    record.uploadId = response.uploadId
    record.state = "open"
    try await journal.update(record)
    for (part, bytes) in zip(fixture.0.parts, fixture.1) {
      _ = try await service.put(response.uploadId, part, bytes, .init(n: part.n,
        url: "https://synthetic.invalid/transfer", method: "PUT", headers: [:], expiresAt: 1_000))
    }
    // A resumed sender needs service receipts, not another local read of an accepted payload.
    try FileManager.default.removeItem(at: root.appendingPathComponent(fixture.0.bundleId).appendingPathComponent("part-1.sealed"))
    let sender = try sender(journal, service)
    _ = try await sender.resume(bundleId: fixture.0.bundleId)
    let counts = await service.counts(fixture.0.bundleId)
    XCTAssertEqual(counts.status, 3)
    XCTAssertEqual(counts.puts, [1: 1, 2: 1, 3: 1])
    XCTAssertEqual(counts.finishes, 1)
  }

  func testInterruptedUploadsStillCountTowardSixteenObjectLimit() async throws {
    let journal = CloudArrivalJournal(directory: try scratch())
    for _ in 0..<16 {
      let fixture = try descriptor()
      try await stage(fixture, journal: journal)
      var value = try await journal.save(account: Self.account, descriptor: fixture.0, priority: .archive)
      value.uploadId = UUID().uuidString.lowercased()
      value.state = "open"
      try await journal.update(value)
    }
    let fixture = try descriptor()
    try await stage(fixture, journal: journal)
    let service = SenderService()
    let sender = try sender(journal, service)
    do {
      _ = try await sender.send(descriptor: fixture.0, priority: .firstUse)
      XCTFail("Seventeenth open object allowed")
    } catch ArrivalFailure.transferLimit {}
    let counts = await service.counts(fixture.0.bundleId)
    XCTAssertEqual(counts.starts, 0)
    let values = try await journal.recover(account: Self.account)
    XCTAssertEqual(values.filter { $0.state == "open" }.count, 16)
  }

  func testPart429And503RecoverStatusAndRetryOnlyUnacceptedBytes() async throws {
    let journal = CloudArrivalJournal(directory: try scratch())
    let fixture = try descriptor()
    try await stage(fixture, journal: journal)
    let service = SenderService()
    await service.failParts([429, 503])
    let delays = SenderValues<Int64>()
    let sender = try sender(journal, service, sleep: { await delays.append($0) })
    _ = try await sender.send(descriptor: fixture.0, priority: .smallFiles)
    let counts = await service.counts(fixture.0.bundleId)
    XCTAssertEqual(counts.status, 2)
    XCTAssertEqual(counts.puts[1], 1)
    let values = await delays.values
    XCTAssertEqual(values, [7_000, 7_000])
  }

  func testExpiredTicketRefreshesWithoutRestartingObject() async throws {
    let journal = CloudArrivalJournal(directory: try scratch())
    let fixture = try descriptor()
    try await stage(fixture, journal: journal)
    let service = SenderService()
    await service.failParts([410])
    let sender = try sender(journal, service)
    _ = try await sender.send(descriptor: fixture.0, priority: .firstUse)
    let counts = await service.counts(fixture.0.bundleId)
    XCTAssertEqual(counts.starts, 1)
    XCTAssertEqual(counts.puts[1], 1)
    XCTAssertEqual(counts.status, 1)
  }

  func testCrashDuringCompletionReplaysPersistedFinishIdentity() async throws {
    let root = try scratch()
    let journal = CloudArrivalJournal(directory: root)
    let fixture = try descriptor()
    try await stage(fixture, journal: journal)
    var record = try await journal.save(account: Self.account, descriptor: fixture.0, priority: .code)
    let service = SenderService()
    let start = try await service.start(.init(requestId: record.startRequestId, descriptor: fixture.0))
    record.uploadId = start.uploadId
    record.state = "finishing"
    try await journal.update(record)
    let part = fixture.0.parts[0]
    let stored = try await service.put(start.uploadId, part, fixture.1[0], .init(n: 1,
      url: "https://synthetic.invalid/transfer", method: "PUT", headers: [:], expiresAt: 1_000))
    try await journal.accept(bundleId: fixture.0.bundleId, account: Self.account, uploadId: start.uploadId,
      receipt: .init(n: 1, bytes: stored.bytes, sha256: stored.sha256, etag: stored.etag, storedAt: stored.storedAt))
    await service.completing(fixture.0.bundleId)
    let sender = try sender(CloudArrivalJournal(directory: root), service)
    _ = try await sender.resume(bundleId: fixture.0.bundleId)
    let identities = await service.finishRequests(fixture.0.bundleId)
    XCTAssertEqual(identities, [record.finishRequestId])
    let counts = await service.counts(fixture.0.bundleId)
    XCTAssertEqual(counts.starts, 1)
    XCTAssertEqual(counts.puts[1], 1)
    XCTAssertEqual(counts.finishes, 1)
  }

  func testConcurrentStartsAtomicallyRespectDurableObjectLimit() async throws {
    let journal = CloudArrivalJournal(directory: try scratch())
    for _ in 0..<15 {
      let fixture = try descriptor()
      try await stage(fixture, journal: journal)
      var value = try await journal.save(account: Self.account, descriptor: fixture.0, priority: .archive)
      value.uploadId = UUID().uuidString.lowercased()
      value.state = "open"
      try await journal.update(value)
    }
    var ids = [String]()
    for _ in 0..<2 {
      let fixture = try descriptor()
      try await stage(fixture, journal: journal)
      _ = try await journal.save(account: Self.account, descriptor: fixture.0, priority: .firstUse)
      ids.append(fixture.0.bundleId)
    }
    let admitted = try await withThrowingTaskGroup(of: Bool.self) { group in
      for id in ids {
        group.addTask {
          do {
            _ = try await journal.beginAttempt(bundleId: id, account: Self.account)
            return true
          }
          catch ArrivalFailure.transferLimit { return false }
        }
      }
      var count = 0
      for try await value in group { if value { count += 1 } }
      return count
    }
    XCTAssertEqual(admitted, 1)
    let records = try await journal.recover(account: Self.account)
    XCTAssertEqual(records.filter { ["starting", "open"].contains($0.state) }.count, 16)
  }

  func testWrongFinishReceiptDoesNotMarkArrived() async throws {
    let journal = CloudArrivalJournal(directory: try scratch())
    let fixture = try descriptor()
    try await stage(fixture, journal: journal)
    let service = SenderService()
    await service.corruptFinish()
    let sender = try sender(journal, service)
    do {
      _ = try await sender.send(descriptor: fixture.0, priority: .firstUse)
      XCTFail("Wrong proof accepted")
    }
    catch ArrivalFailure.checksumMismatch {}
    let value = try await journal.record(bundleId: fixture.0.bundleId, account: Self.account)
    XCTAssertNil(value.receipt)
    XCTAssertEqual(value.state, "finishing")
  }
}

private actor SenderValues<T: Sendable> {
  var values = [T]()
  func append(_ value: T) { values.append(value) }
}

private actor SenderGate {
  var labels = [String]()
  var peak = 0
  private var active = 0
  private var opened = false
  private var held = [CheckedContinuation<Void, Never>]()
  private var observers = [(Int, CheckedContinuation<Void, Never>)]()
  func enter(_ label: String) async {
    labels.append(label)
    active += 1
    peak = max(peak, active)
    let ready = observers.filter { labels.count >= $0.0 }
    observers.removeAll { labels.count >= $0.0 }
    for (_, continuation) in ready { continuation.resume() }
    if !opened { await withCheckedContinuation { held.append($0) } }
    active -= 1
  }
  func waitFor(_ count: Int) async {
    if labels.count < count { await withCheckedContinuation { observers.append((count, $0)) } }
  }
  func open() {
    opened = true
    let pending = held
    held.removeAll()
    for value in pending { value.resume() }
  }
}

private actor SenderClock {
  var delays = [Int64]()
  private var sleeping: CheckedContinuation<Void, any Error>?
  private var observer: CheckedContinuation<Void, Never>?
  func sleep(_ delay: Int64) async throws {
    delays.append(delay)
    observer?.resume()
    observer = nil
    try await withCheckedThrowingContinuation { sleeping = $0 }
  }
  func waitForSleep() async {
    if delays.isEmpty { await withCheckedContinuation { observer = $0 } }
  }
  func wake() {
    sleeping?.resume()
    sleeping = nil
  }
}

private actor SenderService {
  struct Object {
    let descriptor: ArrivalDescriptor
    var uploadId: String
    var requests = [String]()
    var receipts = [Int: ArrivalStoredPart]()
    var puts = [Int: Int]()
    var starts = 1
    var status = 0
    var finishes = 0
    var expired = false
    var committed: ArrivalBundleReceipt?
    var completing = false
    var finishIds = [String]()
  }
  struct Counts: Sendable {
    let stored: Int
    let puts: [Int: Int]
    let starts: Int
    let status: Int
    let finishes: Int
  }
  private var objects = [String: Object]()
  private var finishUploads = [String: String]()
  private var interrupted = false
  private var waitingForFirst = [CheckedContinuation<Void, Never>]()
  private var startAckLost = false
  private var finishAckLost = false
  private var badFinish = false
  private var failures = [Int]()
  private var partFailures = [Int]()
  private var pageSize = 200
  nonisolated func port() -> ArrivalSenderTransport {
    .init(start: { try await self.start($0) }, put: { try await self.put($0, $1, $2, $3) },
      initialTicket: { .init(n: $0.n, url: "https://synthetic.invalid/transfer", method: "PUT", headers: [:], expiresAt: $0.expiresAt) },
      status: { try await self.status($0, $1) }, tickets: { try await self.tickets($0, $1) }, finish: { try await self.finish($0, $1) })
  }
  func breakAfterFirstPart() { interrupted = true }
  func restoreConnection() { interrupted = false }
  func loseStartAck() { startAckLost = true }
  func loseFinishAck() { finishAckLost = true }
  func corruptFinish() { badFinish = true }
  func failStarts(_ codes: [Int]) { failures = codes }
  func failParts(_ codes: [Int]) { partFailures = codes }
  func paginate(_ size: Int) { pageSize = size }
  func expire(_ id: String) { objects[id]?.expired = true }
  func completing(_ id: String) { objects[id]?.completing = true }
  func rememberFinish(_ id: String, requestId: String) { finishUploads[requestId] = objects[id]?.uploadId }
  func finishRequests(_ id: String) -> [String] { objects[id]?.finishIds ?? [] }
  func counts(_ id: String) -> Counts {
    let object = objects[id]
    return .init(stored: object?.receipts.count ?? 0, puts: object?.puts ?? [:], starts: object?.starts ?? 0,
      status: object?.status ?? 0, finishes: object?.finishes ?? 0)
  }
  func startRequests(_ id: String) -> [String] { objects[id]?.requests ?? [] }
  func start(_ request: ArrivalStartRequest) throws -> ArrivalStartAnswer {
    if !failures.isEmpty {
      throw ArrivalFailure.remote(status: failures.removeFirst(), detail: .init(code: "busy", retryable: true,
        requestId: request.requestId, retryAfterMs: 7_000))
    }
    let id = request.descriptor.bundleId
    if var old = objects[id] {
      guard old.descriptor == request.descriptor else { throw ArrivalFailure.checksumMismatch }
      old.requests.append(request.requestId)
      if old.expired {
        old.expired = false
        old.uploadId = UUID().uuidString.lowercased()
        old.starts += 1
        old.receipts = [:]
      }
      objects[id] = old
    } else { objects[id] = .init(descriptor: request.descriptor, uploadId: UUID().uuidString.lowercased(), requests: [request.requestId]) }
    guard let object = objects[id] else { throw ArrivalFailure.unavailable }
    if startAckLost {
      startAckLost = false
      throw URLError(.networkConnectionLost)
    }
    return .init(requestId: request.requestId, bundleId: id, uploadId: object.uploadId,
      descriptorHash: try CloudArrivalWire.descriptorHash(request.descriptor), expiresAt: 1_000,
      parts: request.descriptor.parts.prefix(8).map { .init(n: $0.n, putTicket: "opaque", expiresAt: 1_000) })
  }
  func put(_ upload: String, _ part: ArrivalPart, _ bytes: Data, _ ticket: ArrivalTransferTicket) async throws -> ArrivalPartReceipt {
    guard let id = objects.first(where: { $0.value.uploadId == upload })?.key, var object = objects[id] else { throw ArrivalFailure.unavailable }
    guard ticket.method == "PUT", CloudSecretsCrypto.hash(bytes) == part.sha256 else { throw ArrivalFailure.checksumMismatch }
    if !partFailures.isEmpty {
      let code = partFailures.removeFirst()
      throw ArrivalFailure.remote(status: code, detail: .init(code: code == 410 ? "ticket_expired" : "busy", retryable: code != 410,
        requestId: UUID().uuidString.lowercased(), retryAfterMs: 7_000))
    }
    if interrupted && part.n != 1 {
      if object.receipts[1] == nil { await withCheckedContinuation { waitingForFirst.append($0) } }
      throw URLError(.networkConnectionLost)
    }
    object.puts[part.n, default: 0] += 1
    let receipt = ArrivalStoredPart(n: part.n, bytes: part.bytes, sha256: part.sha256, etag: "opaque", storedAt: 1)
    object.receipts[part.n] = receipt
    objects[id] = object
    let waiting = waitingForFirst
    waitingForFirst.removeAll()
    for continuation in waiting { continuation.resume() }
    if interrupted { throw URLError(.networkConnectionLost) }
    return .init(requestId: UUID().uuidString.lowercased(), uploadId: upload, partNumber: part.n,
      bytes: receipt.bytes, sha256: receipt.sha256, etag: receipt.etag, storedAt: receipt.storedAt)
  }
  func status(_ id: String, _ cursor: ArrivalCounter?) throws -> ArrivalStatusAnswer {
    guard var object = objects[id] else { throw ArrivalFailure.unavailable }
    object.status += 1
    objects[id] = object
    if object.expired { throw ArrivalFailure.remote(status: 410, detail: .init(code: "upload_expired", retryable: false, requestId: UUID().uuidString.lowercased())) }
    let remaining = object.receipts.values.filter { $0.n > Int(cursor?.value ?? 0) }.sorted { $0.n < $1.n }
    let page = Array(remaining.prefix(pageSize))
    let next = remaining.count > page.count ? page.last.map { String($0.n) } : nil
    return .init(requestId: UUID().uuidString.lowercased(), bundleId: id, uploadId: object.uploadId,
      descriptorHash: try CloudArrivalWire.descriptorHash(object.descriptor), state: object.committed == nil ? (object.completing ? "completing" : "open") : "committed",
      expiresAt: 1_000, parts: page, nextCursor: next, receipt: object.committed)
  }
  func tickets(_ id: String, _ request: ArrivalTicketsRequest) throws -> ArrivalTicketsAnswer {
    guard request.direction == "upload", objects[id] != nil else { throw ArrivalFailure.invalidWire }
    return .init(requestId: request.requestId, tickets: request.partNumbers.map {
      .init(n: $0, url: "https://synthetic.invalid/transfer", method: "PUT", headers: [:], expiresAt: 1_000)
    })
  }
  func finish(_ id: String, _ request: ArrivalFinishRequest) throws -> ArrivalFinishAnswer {
    guard var object = objects[id], object.receipts.count == object.descriptor.parts.count else { throw ArrivalFailure.unavailable }
    if let previous = finishUploads[request.requestId], previous != object.uploadId {
      throw ArrivalFailure.remote(status: 409, detail: .init(code: "id_reused", retryable: false, requestId: request.requestId))
    }
    finishUploads[request.requestId] = object.uploadId
    object.finishes += 1
    object.finishIds.append(request.requestId)
    let receipt = ArrivalBundleReceipt(bundleId: id, descriptorHash: request.descriptorHash, cipherBytes: object.descriptor.cipherBytes,
      partsRoot: badFinish ? String(repeating: "f", count: 64) : request.partsRoot, committedAt: 2, sequence: try ArrivalCounter(1))
    object.committed = receipt
    objects[id] = object
    if finishAckLost {
      finishAckLost = false
      throw URLError(.networkConnectionLost)
    }
    return .init(requestId: request.requestId, bundleId: id, descriptorHash: receipt.descriptorHash,
      cipherBytes: receipt.cipherBytes, partsRoot: receipt.partsRoot, committedAt: receipt.committedAt, sequence: receipt.sequence)
  }
}

extension ArrivalSenderTests {
  func testJoinedPublicationKeepsMixedDeleteAuthorityAndSignedMembership() async throws {
    let fixture = try descriptor()
    let hash = try CloudArrivalWire.descriptorHash(fixture.0)
    let inventory = ArrivalInventory(complete: true, items: try .init(2), bytes: try .init(10), root: hash,
      kinds: [.init(kind: "memory", items: try .init(2), bytes: try .init(10), root: hash)],
      leaves: [.init(kind: "memory", projectId: nil, items: try .init(2), bytes: try .init(10), root: hash)])
    let intent = ArrivalDeleteIntent(scope: "everywhere", by: "ai", mac: Self.device, session: "captured-session",
      at: 10, group: fixture.0.bundleId, removals: [.init(kind: "memory", projectId: nil, items: try .init(1))])
    let draft = ArrivalPublishIndexRequest(requestId: fixture.0.bundleId, scope: "account", projectId: nil,
      parentGeneration: try .init(1), descriptorHash: hash, indexBundleIds: [fixture.0.bundleId], inventory: inventory,
      signature: "", members: [.init(bundleId: fixture.0.bundleId, descriptorHash: hash)], deleteIntent: intent)
    let expected = try CloudArrivalWire.indexSignatureMessage(subject: Self.account, request: draft)
    let answer = try await CloudArrivalSender.publishIndex(draft, subject: Self.account, signer: { bytes in
      XCTAssertEqual(bytes, expected)
      return CloudSecretsCrypto.encode(Data(repeating: 1, count: 64))
    }, publish: { request in
      XCTAssertEqual(request.deleteIntent, intent)
      XCTAssertEqual(request.members, draft.members)
      XCTAssertEqual(request.inventory.leaves, inventory.leaves)
      XCTAssertEqual(request.inventory.items.value, 2)
      XCTAssertFalse(request.signature.isEmpty)
      return .init(requestId: request.requestId, generation: try .init(2), parentGeneration: request.parentGeneration,
        descriptorHash: hash, inventory: request.inventory, sequence: try .init(1), committedAt: 10)
    })
    XCTAssertEqual(answer.generation.value, 2)
  }
}
