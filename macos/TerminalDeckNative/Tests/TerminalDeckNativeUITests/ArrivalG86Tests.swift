import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// Write-only owner tests. All bytes, accounts, signatures and service ports are synthetic.
final class ArrivalG86Tests: XCTestCase, @unchecked Sendable {
  private static let account = "10000000-0000-4000-8000-000000000001"
  private static let otherAccount = "10000000-0000-4000-8000-000000000002"
  private static let device = "10000000-0000-4000-8000-000000000003"
  private static let version = "10000000-0000-4000-8000-000000000004"
  private static let root = Data(repeating: 19, count: 32)
  private enum Failure: Error { case fixture, submit, capture }

  private func scratch() throws -> URL {
    let directory = Bundle(for: ArrivalG86Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g86-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: directory) }
    return directory.resolvingSymlinksInPath()
  }

  private func upload(_ directory: URL, service: Service = Service(), clock: Clock = Clock()) async throws
    -> (CloudArrivalSender, CloudArrivalJournal, ArrivalSealedBundle) {
    let bundle = try await sealed()
    let journal = CloudArrivalJournal(directory: directory)
    try await journal.stage(bundleId: bundle.descriptor.bundleId, part: XCTUnwrap(bundle.descriptor.parts.first), ciphertext: bundle.ciphertext)
    await service.setClock(clock)
    let sender = try CloudArrivalSender(account: Self.account, journal: journal,
      transport: ArrivalSenderTransport(transport: service), pump: ArrivalTransferPump(), sleep: { _ in },
      clock: { clock.wall }, monotonicNanoseconds: { clock.now })
    return (sender, journal, bundle)
  }

  private func sealed(subject: String = account, bytes: Data = Data(repeating: 23, count: 4096),
    record: String = "original", project: String? = nil, key: P256.Signing.PrivateKey = .init()) async throws -> ArrivalSealedBundle {
    let slice = ArrivalManifestSlice(entryId: record, versionId: Self.version, fileOffset: .zero,
      partOffset: .zero, length: try .init(Int64(bytes.count)), sha256: CloudSecretsCrypto.hash(bytes))
    return try await CloudArrivalBundle(context: .init(subject: subject, projectId: project, kind: "memory", storageClass: .brain,
      keyEpoch: 1, createdBy: Self.device, createdAt: 1)).seal(manifest: [slice], rootKey: Self.root,
      signer: { CloudSecretsCrypto.encode(try key.signature(for: $0).rawRepresentation) }, read: Self.reader(bytes))
  }

  private static func reader(_ bytes: Data) -> CloudArrivalBundle.Read {
    { offset, maximum in
      guard offset >= 0, offset < bytes.count else { return Data() }
      return bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + maximum))
    }
  }

  private func listen(_ sender: CloudArrivalSender, log: Samples, until bundle: String) async -> (UUID, XCTestExpectation) {
    let delivered = expectation(description: "successful ciphertext handoff")
    let token = await sender.arrivalObserveTransfers { sample in
      await log.append(sample)
      if sample.bundleId == bundle { delivered.fulfill() }
    }
    return (token, delivered)
  }

  private func send(_ bundle: ArrivalSealedBundle, through sender: CloudArrivalSender) async throws {
    _ = try await sender.send(descriptor: bundle.descriptor, priority: .firstUse)
  }

  func testSuccessfulPUTMeasuresCiphertextAndOnlyMonotonicTransportTime() async throws {
    let clock = Clock(), service = Service()
    await service.changeWallDuringPut()
    let (sender, journal, bundle) = try await upload(scratch(), service: service, clock: clock)
    let log = Samples(), (token, delivered) = await listen(sender, log: log, until: bundle.descriptor.bundleId)
    try await send(bundle, through: sender)
    await fulfillment(of: [delivered], timeout: 2)
    await sender.arrivalRemoveTransferObserver(token)
    let samples = await log.values
    XCTAssertEqual(samples.count, 1)
    let sample = try XCTUnwrap(samples.first)
    XCTAssertEqual(sample.bundleId, bundle.descriptor.bundleId)
    XCTAssertEqual(sample.partNumber, 1)
    XCTAssertEqual(sample.bytes, Int64(bundle.ciphertext.count))
    XCTAssertNotEqual(sample.bytes, 4096)
    XCTAssertEqual(sample.elapsedNanoseconds, 9_000_000)
    guard case .upload = sample.direction else { return XCTFail("Wrong direction") }
    let saved = try await journal.record(bundleId: sample.bundleId, account: Self.account)
    XCTAssertEqual(saved.receipt?.cipherBytes.value, sample.bytes)
    XCTAssertEqual(clock.wall, -1000)
  }

  func testCommittedReceiptReplayAndNewSenderEmitNoHistoricalSample() async throws {
    let directory = try scratch(), service = Service()
    let (first, journal, bundle) = try await upload(directory, service: service)
    try await send(bundle, through: first)
    let recovered = try CloudArrivalSender(account: Self.account, journal: CloudArrivalJournal(directory: directory),
      transport: ArrivalSenderTransport(transport: service), pump: ArrivalTransferPump(), clock: { 100 })
    let sentinel = try await sealed(record: "next")
    try await journal.stage(bundleId: sentinel.descriptor.bundleId, part: XCTUnwrap(sentinel.descriptor.parts.first), ciphertext: sentinel.ciphertext)
    let log = Samples(), (token, delivered) = await listen(recovered, log: log, until: sentinel.descriptor.bundleId)
    _ = try await recovered.resume(bundleId: bundle.descriptor.bundleId)
    _ = try await recovered.resume(bundleId: bundle.descriptor.bundleId)
    try await send(sentinel, through: recovered)
    await fulfillment(of: [delivered], timeout: 2)
    await recovered.arrivalRemoveTransferObserver(token)
    let samples = await log.values, count = await service.puts(bundle.descriptor.bundleId)
    XCTAssertEqual(samples.map(\.bundleId), [sentinel.descriptor.bundleId])
    XCTAssertEqual(count, 1)
  }

  func testLostPUTAcknowledgementStatusRecoveryDoesNotInventTiming() async throws {
    let service = Service()
    await service.configure(.losePutReply)
    let (sender, journal, bundle) = try await upload(scratch(), service: service)
    let next = try await sealed(record: "next")
    try await journal.stage(bundleId: next.descriptor.bundleId, part: XCTUnwrap(next.descriptor.parts.first), ciphertext: next.ciphertext)
    let log = Samples(), (token, delivered) = await listen(sender, log: log, until: next.descriptor.bundleId)
    try await send(bundle, through: sender)
    try await send(next, through: sender)
    await fulfillment(of: [delivered], timeout: 2)
    await sender.arrivalRemoveTransferObserver(token)
    let samples = await log.values, count = await service.puts(bundle.descriptor.bundleId)
    XCTAssertEqual(samples.map(\.bundleId), [next.descriptor.bundleId])
    XCTAssertEqual(count, 1)
  }

  func testExpiredUploadRetransmitsExactBytesWithoutLogicalDoubleCount() async throws {
    let service = Service()
    await service.configure(.expireAtFinish)
    let (sender, _, bundle) = try await upload(scratch(), service: service)
    let log = Samples(), (token, delivered) = await listen(sender, log: log, until: bundle.descriptor.bundleId)
    try await send(bundle, through: sender)
    await fulfillment(of: [delivered], timeout: 2)
    await sender.arrivalRemoveTransferObserver(token)
    let samples = await log.values, count = await service.puts(bundle.descriptor.bundleId)
    XCTAssertEqual(count, 2)
    XCTAssertEqual(samples.count, 1)
    XCTAssertEqual(samples.first?.bytes, bundle.descriptor.cipherBytes.value)
    let bodies = await service.bodies(bundle.descriptor.bundleId)
    XCTAssertEqual(bodies, [bundle.ciphertext, bundle.ciphertext])
  }

  func testLostFinishReplyDoesNotResampleAlreadyAcceptedPart() async throws {
    let service = Service()
    await service.configure(.loseFinishReply)
    let (sender, _, bundle) = try await upload(scratch(), service: service)
    let log = Samples(), (token, delivered) = await listen(sender, log: log, until: bundle.descriptor.bundleId)
    try await send(bundle, through: sender)
    await fulfillment(of: [delivered], timeout: 2)
    await sender.arrivalRemoveTransferObserver(token)
    let samples = await log.values, count = await service.puts(bundle.descriptor.bundleId)
    XCTAssertEqual(samples.count, 1)
    XCTAssertEqual(count, 1)
  }

  func testFailedPUTContributesNeitherBytesNorFailedAttemptDuration() async throws {
    let service = Service(), clock = Clock()
    await service.configure(.failPut)
    let (sender, _, bundle) = try await upload(scratch(), service: service, clock: clock)
    let log = Samples(), (token, delivered) = await listen(sender, log: log, until: bundle.descriptor.bundleId)
    try await send(bundle, through: sender)
    await fulfillment(of: [delivered], timeout: 2)
    await sender.arrivalRemoveTransferObserver(token)
    let samples = await log.values, attempts = await service.attempts
    XCTAssertEqual(attempts, 2)
    XCTAssertEqual(samples.count, 1)
    XCTAssertEqual(samples.first?.elapsedNanoseconds, 9_000_000)
  }

  func testMismatchingReceiptFieldsNeverProduceASample() async throws {
    // Five independently exercised authority boundaries, not five declared methods.
    for damage in Service.Damage.allCases {
      let service = Service()
      await service.configure(.receipt(damage))
      let (sender, journal, bundle) = try await upload(scratch(), service: service)
      let next = try await sealed(record: "sentinel")
      try await journal.stage(bundleId: next.descriptor.bundleId, part: XCTUnwrap(next.descriptor.parts.first), ciphertext: next.ciphertext)
      let log = Samples(), (token, delivered) = await listen(sender, log: log, until: next.descriptor.bundleId)
      do { try await send(bundle, through: sender); XCTFail("Invalid receipt accepted") }
      catch ArrivalFailure.checksumMismatch {}
      try await send(next, through: sender)
      await fulfillment(of: [delivered], timeout: 2)
      await sender.arrivalRemoveTransferObserver(token)
      let values = await log.values
      XCTAssertEqual(values.map(\.bundleId), [next.descriptor.bundleId], "Receipt field: \(damage)")
    }
  }

  func testCancelledPUTReplyCannotBecomeAcknowledgementOrSample() async throws {
    let gate = Gate(), service = Service()
    await service.holdPut(gate)
    let (sender, journal, bundle) = try await upload(scratch(), service: service)
    let log = Samples(), token = await sender.arrivalObserveTransfers { await log.append($0) }
    let task = Task { try await self.send(bundle, through: sender) }
    await gate.waitForEntry()
    task.cancel()
    await gate.release()
    do { try await task.value; XCTFail("Cancelled transfer completed") } catch is CancellationError {}
    await sender.arrivalRemoveTransferObserver(token)
    let record = try await journal.record(bundleId: bundle.descriptor.bundleId, account: Self.account)
    let samples = await log.values
    XCTAssertNil(record.parts.first?.receipt)
    XCTAssertTrue(samples.isEmpty)
    let retained = try await journal.read(bundleId: bundle.descriptor.bundleId, part: XCTUnwrap(bundle.descriptor.parts.first))
    XCTAssertEqual(retained, bundle.ciphertext)
  }

  func testJournalAccountMismatchPreventsTransportAndSample() async throws {
    let directory = try scratch(), service = Service()
    let (_, journal, bundle) = try await upload(directory, service: service)
    _ = try await journal.save(account: Self.account, descriptor: bundle.descriptor, priority: .firstUse)
    let other = try CloudArrivalSender(account: Self.otherAccount, journal: journal,
      transport: ArrivalSenderTransport(transport: service), pump: ArrivalTransferPump())
    let log = Samples(), token = await other.arrivalObserveTransfers { await log.append($0) }
    do { _ = try await other.resume(bundleId: bundle.descriptor.bundleId); XCTFail("Wrong account read") }
    catch ArrivalFailure.identityMismatch {}
    await other.arrivalRemoveTransferObserver(token)
    let samples = await log.values, attempts = await service.attempts
    XCTAssertTrue(samples.isEmpty)
    XCTAssertEqual(attempts, 0)
  }

  func testZeroOrRegressingMonotonicReadDoesNotManufactureDuration() async throws {
    for advance in [Int64(0), -1] {
      let clock = Clock(), service = Service()
      await service.setAdvance(advance)
      let (sender, journal, bundle) = try await upload(scratch(), service: service, clock: clock)
      let next = try await sealed(record: "sentinel")
      try await journal.stage(bundleId: next.descriptor.bundleId, part: XCTUnwrap(next.descriptor.parts.first), ciphertext: next.ciphertext)
      let log = Samples(), (token, delivered) = await listen(sender, log: log, until: next.descriptor.bundleId)
      try await send(bundle, through: sender)
      await service.setAdvance(9_000_000)
      try await send(next, through: sender)
      await fulfillment(of: [delivered], timeout: 2)
      await sender.arrivalRemoveTransferObserver(token)
      let samples = await log.values
      XCTAssertEqual(samples.map(\.bundleId), [next.descriptor.bundleId])
    }
  }

  func testObserverRemovalWaitsForItsCallbackAndLeavesOtherStreamAlive() async throws {
    let (sender, journal, bundle) = try await upload(scratch())
    let blocked = Gate(), removed = Flag(), first = Samples(), other = Samples()
    let token = await sender.arrivalObserveTransfers { sample in await first.append(sample); await blocked.hold() }
    let next = try await sealed(record: "sentinel")
    try await journal.stage(bundleId: next.descriptor.bundleId, part: XCTUnwrap(next.descriptor.parts.first), ciphertext: next.ciphertext)
    let (otherToken, delivered) = await listen(sender, log: other, until: next.descriptor.bundleId)
    let sending = Task { try await self.send(bundle, through: sender) }
    await blocked.waitForEntry()
    let removal = Task { await sender.arrivalRemoveTransferObserver(token); await removed.set() }
    await blocked.waitForCancellation()
    let beforeDrain = await removed.value
    XCTAssertFalse(beforeDrain)
    await blocked.release()
    await removal.value
    try await sending.value
    try await send(next, through: sender)
    await fulfillment(of: [delivered], timeout: 2)
    await sender.arrivalRemoveTransferObserver(otherToken)
    let a = await first.values, b = await other.values
    XCTAssertEqual(a.map(\.bundleId), [bundle.descriptor.bundleId])
    XCTAssertEqual(b.map(\.bundleId), [bundle.descriptor.bundleId, next.descriptor.bundleId])
  }

  func testObserverBackpressureReleasesTransportSlotForOtherWork() async throws {
    let service = Service(), clock = Clock(), pump = ArrivalTransferPump()
    let (_, journal, bundle) = try await upload(scratch(), service: service, clock: clock)
    let sender = try CloudArrivalSender(account: Self.account, journal: journal,
      transport: ArrivalSenderTransport(transport: service), pump: pump, clock: { 100 }, monotonicNanoseconds: { clock.now })
    let slots = Gate(), observer = Gate(), sendingDone = Flag()
    let occupied = expectation(description: "seven existing transfer slots")
    occupied.expectedFulfillmentCount = 7
    let held = (0..<7).map { _ in Task {
      try await pump.withSlot(priority: .firstUse) { occupied.fulfill(); await slots.hold() }
    } }
    await fulfillment(of: [occupied], timeout: 2)
    let token = await sender.arrivalObserveTransfers { _ in await observer.hold() }
    let sending = Task { try await self.send(bundle, through: sender); await sendingDone.set() }
    await observer.waitForEntry()
    let complete = await sendingDone.value
    XCTAssertFalse(complete)
    let probeEntered = expectation(description: "last transport slot remains available")
    let probe = Task { try await pump.withSlot(priority: .firstUse) { probeEntered.fulfill() } }
    await fulfillment(of: [probeEntered], timeout: 2)
    await observer.release()
    await slots.release()
    try await sending.value
    try await probe.value
    for task in held { try await task.value }
    await sender.arrivalRemoveTransferObserver(token)
  }

  func testSelfRemovalUnwindsAndOldTokenCannotRemoveNewSubscription() async throws {
    let (sender, journal, bundle) = try await upload(scratch())
    let box = Token(), done = expectation(description: "callback removes itself")
    let old = await sender.arrivalObserveTransfers { _ in
      if let token = await box.value { await sender.arrivalRemoveTransferObserver(token) }
      done.fulfill()
    }
    await box.set(old)
    try await send(bundle, through: sender)
    await fulfillment(of: [done], timeout: 2)
    let next = try await sealed(record: "sentinel")
    try await journal.stage(bundleId: next.descriptor.bundleId, part: XCTUnwrap(next.descriptor.parts.first), ciphertext: next.ciphertext)
    let log = Samples(), (current, delivered) = await listen(sender, log: log, until: next.descriptor.bundleId)
    await sender.arrivalRemoveTransferObserver(old)
    try await send(next, through: sender)
    await fulfillment(of: [delivered], timeout: 2)
    await sender.arrivalRemoveTransferObserver(current)
    let samples = await log.values
    XCTAssertEqual(samples.map(\.bundleId), [next.descriptor.bundleId])
  }

  func testReconstructedJournalStatusReceiptsSuppressPreviouslyAcceptedSlices() async throws {
    let directory = try scratch(), service = Service()
    let (_, journal, bundle) = try await upload(directory, service: service)
    var record = try await journal.save(account: Self.account, descriptor: bundle.descriptor, priority: .firstUse)
    let start = try await service.start(.init(requestId: record.startRequestId, descriptor: bundle.descriptor))
    record.uploadId = start.uploadId
    record.state = "open"
    try await journal.update(record)
    let part = try XCTUnwrap(bundle.descriptor.parts.first)
    _ = try await service.put(uploadId: start.uploadId, part: part, ciphertext: bundle.ciphertext,
      ticket: .init(n: 1, url: "https://synthetic.invalid/part", method: "PUT", headers: [:], expiresAt: 100_000))
    // The process dies before saving that acknowledgement. Status may recover it, not its elapsed time.
    let recovered = try CloudArrivalSender(account: Self.account, journal: CloudArrivalJournal(directory: directory),
      transport: ArrivalSenderTransport(transport: service), pump: ArrivalTransferPump(), clock: { 100 })
    let next = try await sealed(record: "sentinel")
    try await journal.stage(bundleId: next.descriptor.bundleId, part: XCTUnwrap(next.descriptor.parts.first), ciphertext: next.ciphertext)
    let log = Samples(), (token, delivered) = await listen(recovered, log: log, until: next.descriptor.bundleId)
    _ = try await recovered.resume(bundleId: bundle.descriptor.bundleId)
    try await send(next, through: recovered)
    await fulfillment(of: [delivered], timeout: 2)
    await recovered.arrivalRemoveTransferObserver(token)
    let puts = await service.puts(bundle.descriptor.bundleId), values = await log.values
    XCTAssertEqual(puts, 1)
    XCTAssertEqual(values.map(\.bundleId), [next.descriptor.bundleId])
  }

  func testActualSenderHandoffSignsIntermediateUploadThroughExistingW7Owner() async throws {
    let directory = try scratch(), fixture = try await catalog(directory), finish = Gate(), clock = Clock()
    let store = ReportStore(directory: directory), owner = store.owner(service: fixture.service)
    let samples = BackendArrivalTransferSamples(reporter: owner, lifetime: store.lifetime)
    let reporting = try adapter(samples, lifetime: store.lifetime, index: { fixture.index })
    addTeardownBlock { await reporting.stop(); await samples.stop(); await owner.stopAndDrain() }
    let journal = CloudArrivalJournal(directory: directory.appendingPathComponent("outbox"))
    let part = try XCTUnwrap(fixture.payload.descriptor.parts.first)
    try await journal.stage(bundleId: fixture.payload.descriptor.bundleId, part: part, ciphertext: fixture.payload.ciphertext)
    await fixture.service.setClock(clock)
    await fixture.service.holdFinish(finish)
    let sender = try CloudArrivalSender(account: Self.account, journal: journal,
      transport: ArrivalSenderTransport(transport: fixture.service), pump: ArrivalTransferPump(), clock: { 100 },
      monotonicNanoseconds: { clock.now })
    let delivered = expectation(description: "signed while bundle finish is still suspended")
    let token = await sender.arrivalObserveTransfers { sample in
      do { try await reporting.recordTransfer(sample) } catch { XCTFail("Measured handoff failed: \(type(of: error))") }
      delivered.fulfill()
    }
    let sending = Task { try await self.send(fixture.payload, through: sender) }
    await finish.waitForEntry()
    await fulfillment(of: [delivered], timeout: 3)
    let reports = store.reports
    XCTAssertEqual(reports.count, 1)
    let report = try XCTUnwrap(reports.first)
    XCTAssertEqual(report.direction, "upload")
    XCTAssertEqual(report.generation, fixture.index.generation)
    XCTAssertEqual(report.sample.transferredBytes.value, Int64(fixture.payload.ciphertext.count))
    XCTAssertEqual(report.sample.activeMilliseconds, 9)
    XCTAssertEqual(store.fetches, 0)
    try store.verify(report)
    await finish.release()
    try await sending.value
    await sender.arrivalRemoveTransferObserver(token)
  }

  func testCapturePackAndTrueZeroNeverBecomeTransferRateSamples() async throws {
    let directory = try scratch(), fixture = try await catalog(directory, empty: true)
    let store = ReportStore(directory: directory), owner = store.owner(service: fixture.service)
    let samples = BackendArrivalTransferSamples(reporter: owner, lifetime: store.lifetime)
    let reporting = try adapter(samples, lifetime: store.lifetime, index: { fixture.index })
    addTeardownBlock { await reporting.stop(); await samples.stop(); await owner.stopAndDrain() }
    let ports = reporting.wrapping(.init(check: {}, known: { [] }, capture: { _ in [] },
      pack: { entries, _ in entries }, publish: { _ in }))
    let entries = try await ports.capture([.init(projectId: nil, kind: "memory")])
    let packed = try await ports.pack(entries, [])
    try await ports.publish(packed)
    try await reporting.reportTransfers()
    XCTAssertTrue(store.reports.isEmpty)
    XCTAssertEqual(fixture.index.inventory.items.value, 0)
    XCTAssertTrue(fixture.index.scanComplete)
  }

  func testLegacyStatusAdapterCannotSilentlyPretendMeasuredOwnerExists() async throws {
    let reporting = BackendArrivalE2UploadReporting(changed: { _ in })
    do { try await reporting.recordTransfer(sample()); XCTFail("Absent measurement sink accepted") }
    catch ArrivalFailure.unavailable {}
    do { try await reporting.reportTransfers(); XCTFail("Absent measurement sink reported zero") }
    catch ArrivalFailure.unavailable {}
    await reporting.stop()
  }

  func testSampleBeforeCatalogIsRetainedUntilVerifiedSelectionWithoutAZeroReport() async throws {
    let directory = try scratch(), fixture = try await catalog(directory), selection = Selection()
    let store = ReportStore(directory: directory), owner = store.owner(service: fixture.service)
    let samples = BackendArrivalTransferSamples(reporter: owner, lifetime: store.lifetime)
    let reporting = try adapter(samples, lifetime: store.lifetime, index: { await selection.value })
    addTeardownBlock { await reporting.stop(); await samples.stop(); await owner.stopAndDrain() }
    do { try await reporting.recordTransfer(sample(fixture.payload)); XCTFail("Missing catalog called complete") }
    catch ArrivalFailure.unavailable {}
    XCTAssertTrue(store.reports.isEmpty)
    await selection.set(fixture.index)
    try await reporting.reportTransfers()
    XCTAssertEqual(store.reports.filter { $0.sample.transferredBytes.value > 0 }.count, 1)
    XCTAssertEqual(store.reports.first?.sample.transferredBytes.value, fixture.payload.descriptor.cipherBytes.value)
  }

  func testWrongAccountAndProjectScopedCatalogCannotReachFullAccountReporter() async throws {
    for boundary in ["account", "project"] {
      let directory = try scratch()
      let fixture = try await catalog(directory, subject: boundary == "account" ? Self.otherAccount : Self.account,
        project: boundary == "project" ? "registered-project" : nil)
      let store = ReportStore(directory: directory), owner = store.owner(service: fixture.service)
      let samples = BackendArrivalTransferSamples(reporter: owner, lifetime: store.lifetime)
      let reporting = try adapter(samples, lifetime: store.lifetime, index: { fixture.index })
      addTeardownBlock { await reporting.stop(); await samples.stop(); await owner.stopAndDrain() }
      do { try await reporting.recordTransfer(sample(fixture.payload)); XCTFail("Foreign/scoped catalog accepted") }
      catch ArrivalReceiveFailure.invalidIndex {}
      XCTAssertTrue(store.reports.isEmpty)
      XCTAssertEqual(store.fetches, 0)
    }
  }

  func testIncompleteInventoryRemainsFailureAndCannotBeReportedAsEmptySuccess() async throws {
    let directory = try scratch(), fixture = try await catalog(directory, empty: true, complete: false)
    let store = ReportStore(directory: directory), owner = store.owner(service: fixture.service)
    let samples = BackendArrivalTransferSamples(reporter: owner, lifetime: store.lifetime)
    let reporting = try adapter(samples, lifetime: store.lifetime, index: { fixture.index })
    addTeardownBlock { await reporting.stop(); await samples.stop(); await owner.stopAndDrain() }
    do { try await reporting.reportTransfers(); XCTFail("Incomplete scan called zero inventory") }
    catch ArrivalReceiveFailure.invalidIndex {}
    XCTAssertTrue(store.reports.isEmpty)
    XCTAssertNil(store.saved)
  }

  func testInvalidSamplesAreRefusedBeforeSignedReporting() async throws {
    let directory = try scratch(), fixture = try await catalog(directory)
    let store = ReportStore(directory: directory), owner = store.owner(service: fixture.service)
    let samples = BackendArrivalTransferSamples(reporter: owner, lifetime: store.lifetime)
    let reporting = try adapter(samples, lifetime: store.lifetime, index: { fixture.index })
    addTeardownBlock { await reporting.stop(); await samples.stop(); await owner.stopAndDrain() }
    let id = fixture.payload.descriptor.bundleId
    let invalid = [sample(fixture.payload, direction: .download),
      sample(fixture.payload, bytes: 0), sample(fixture.payload, bytes: -1), sample(fixture.payload, nanos: 0),
      ArrivalTransferSample(direction: .upload, bundleId: "untrusted-path", partNumber: 1, bytes: 1, elapsedNanoseconds: 1),
      ArrivalTransferSample(direction: .upload, bundleId: id, partNumber: 0, bytes: 1, elapsedNanoseconds: 1),
      ArrivalTransferSample(direction: .upload, bundleId: id, partNumber: CloudArrivalWire.maximumParts + 1, bytes: 1, elapsedNanoseconds: 1)]
    for value in invalid {
      do { try await reporting.recordTransfer(value); XCTFail("Invalid measurement accepted") } catch {}
    }
    XCTAssertTrue(store.reports.isEmpty)
    XCTAssertNil(store.saved)
  }

  func testAccountRevocationWhileSigningPreventsFinalW7JournalCommit() async throws {
    let directory = try scratch(), fixture = try await catalog(directory), sign = Gate()
    let store = ReportStore(directory: directory, signGate: sign), owner = store.owner(service: fixture.service)
    let samples = BackendArrivalTransferSamples(reporter: owner, lifetime: store.lifetime)
    let reporting = try adapter(samples, lifetime: store.lifetime, index: { fixture.index })
    addTeardownBlock { await reporting.stop(); await samples.stop(); await owner.stopAndDrain() }
    let work = Task { try await reporting.recordTransfer(self.sample(fixture.payload)) }
    await sign.waitForEntry()
    store.lifetime.invalidate()
    await sign.release()
    do { try await work.value; XCTFail("Revoked account committed report") } catch is CancellationError {}
    XCTAssertNil(store.saved)
    XCTAssertTrue(store.reports.isEmpty)
  }

  func testAttachmentStopCancelsAndDrainsSuspendedSigningBeforeFinalCommit() async throws {
    let directory = try scratch(), fixture = try await catalog(directory), sign = Gate(), stopped = Flag()
    let store = ReportStore(directory: directory, signGate: sign), owner = store.owner(service: fixture.service)
    let samples = BackendArrivalTransferSamples(reporter: owner, lifetime: store.lifetime)
    let reporting = try adapter(samples, lifetime: store.lifetime, index: { fixture.index })
    addTeardownBlock { await samples.stop(); await owner.stopAndDrain() }
    let work = Task { try await reporting.recordTransfer(self.sample(fixture.payload)) }
    await sign.waitForEntry()
    let stop = Task { await reporting.stop(); await stopped.set() }
    await sign.waitForCancellation()
    let returnedEarly = await stopped.value
    XCTAssertFalse(returnedEarly)
    XCTAssertTrue(store.lifetime.isActive)
    await sign.release()
    await stop.value
    do { try await work.value; XCTFail("Detached attachment committed report") } catch is CancellationError {}
    XCTAssertNil(store.saved)
    XCTAssertTrue(store.reports.isEmpty)
  }

  func testOldAttachmentStopLeavesSharedSinkAndReplacementAttachmentUsable() async throws {
    let directory = try scratch(), fixture = try await catalog(directory)
    let store = ReportStore(directory: directory), owner = store.owner(service: fixture.service)
    let samples = BackendArrivalTransferSamples(reporter: owner, lifetime: store.lifetime)
    let old = try adapter(samples, lifetime: store.lifetime, index: { fixture.index })
    let current = try adapter(samples, lifetime: store.lifetime, index: { fixture.index })
    addTeardownBlock { await current.stop(); await samples.stop(); await owner.stopAndDrain() }
    await old.stop()
    await old.stop()
    do { try await old.recordTransfer(sample(fixture.payload)); XCTFail("Stopped adapter accepted a sample") }
    catch is CancellationError {}
    try await current.recordTransfer(sample(fixture.payload))
    XCTAssertEqual(store.reports.first?.direction, "upload")
    XCTAssertEqual(store.reports.first?.sample.transferredBytes.value, fixture.payload.descriptor.cipherBytes.value)
  }

  func testReplayedTypedEventIsMeasuredOnceAndNeverVerifiesAnOriginal() async throws {
    let directory = try scratch(), fixture = try await catalog(directory)
    let store = ReportStore(directory: directory), owner = store.owner(service: fixture.service)
    let samples = BackendArrivalTransferSamples(reporter: owner, lifetime: store.lifetime)
    let reporting = try adapter(samples, lifetime: store.lifetime, index: { fixture.index })
    addTeardownBlock { await reporting.stop(); await samples.stop(); await owner.stopAndDrain() }
    try await reporting.recordTransfer(sample(fixture.payload))
    try await reporting.recordTransfer(sample(fixture.payload))
    try await reporting.reportTransfers()
    let measured = store.reports.filter { $0.sample.transferredBytes.value > 0 }
    XCTAssertEqual(measured.count, 1)
    XCTAssertEqual(measured.first?.sample.transferredBytes.value, fixture.payload.descriptor.cipherBytes.value)
    XCTAssertTrue(measured.allSatisfy { $0.direction == "upload" })
    XCTAssertTrue(measured.flatMap(\.rows).allSatisfy { $0.verifiedRoot == nil && $0.arrivedBytes == .zero })
    for report in measured { try store.verify(report) }
  }

  func testSubmissionFailureReplaysTheSameDurableSignedEnvelope() async throws {
    let directory = try scratch(), fixture = try await catalog(directory)
    let store = ReportStore(directory: directory), owner = store.owner(service: fixture.service)
    store.failNextSubmission()
    let samples = BackendArrivalTransferSamples(reporter: owner, lifetime: store.lifetime)
    let reporting = try adapter(samples, lifetime: store.lifetime, index: { fixture.index })
    addTeardownBlock { await reporting.stop(); await samples.stop(); await owner.stopAndDrain() }
    do { try await reporting.recordTransfer(sample(fixture.payload)); XCTFail("Failed submit returned success") }
    catch Failure.submit {}
    let persisted = try XCTUnwrap(store.saved)
    XCTAssertFalse(persisted.isEmpty)
    try await reporting.reportTransfers()
    let reports = store.reports
    XCTAssertGreaterThanOrEqual(reports.count, 2)
    XCTAssertEqual(try CloudArrivalWire.encode(reports[0]), try CloudArrivalWire.encode(reports[1]))
    XCTAssertEqual(Set(reports.filter { $0.sample.transferredBytes.value > 0 }.map(\.requestId)).count, 1)
    for report in reports { try store.verify(report) }
  }

  func testReceiverCacheAndPlacementReplayDoNotCountAsNewDownload() async throws {
    let directory = try scratch(), fixture = try await catalog(directory)
    let log = Samples(), delivered = expectation(description: "payload physically downloaded")
    let token = await fixture.receiver.arrivalObserveTransfers { sample in
      await log.append(sample)
      if sample.bundleId == fixture.payload.descriptor.bundleId { delivered.fulfill() }
    }
    // The catalog was read during fixture construction, so this read is a real cache hit.
    _ = try await fixture.receiver.readAccountCatalog(fixture.answer)
    let first = try await fixture.receiver.receive(fixture.index)
    let second = try await fixture.receiver.receive(fixture.index)
    await fulfillment(of: [delivered], timeout: 2)
    await fixture.receiver.arrivalRemoveTransferObserver(token)
    let values = await log.values, downloads = await fixture.service.downloads
    XCTAssertEqual(values.map(\.bundleId), [fixture.payload.descriptor.bundleId])
    let value = try XCTUnwrap(values.first)
    guard case .download = value.direction else { return XCTFail("Download mislabelled") }
    XCTAssertEqual(value.bytes, fixture.payload.descriptor.cipherBytes.value)
    XCTAssertGreaterThan(value.elapsedNanoseconds, 0)
    XCTAssertEqual(downloads[fixture.payload.descriptor.bundleId], 1)
    XCTAssertEqual(first.receipts.count, 1)
    XCTAssertEqual(second.receipts.count, 1)
    XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("placed/original")), fixture.raw)
  }

  func testCorruptDownloadIsRetainedAndOnlySuccessfulRetryIsSampled() async throws {
    let directory = try scratch(), fixture = try await catalog(directory)
    let sentinel = try await catalog(scratch(), empty: true)
    await fixture.service.absorb(sentinel.service)
    let sentinelId = try XCTUnwrap(sentinel.answer.indexBundleIds.first)
    await fixture.service.corruptDownloads(true)
    let log = Samples(), delivered = expectation(description: "valid retry"), barrier = expectation(description: "event queue barrier")
    let token = await fixture.receiver.arrivalObserveTransfers { sample in
      await log.append(sample)
      if sample.bundleId == sentinelId { barrier.fulfill() }
      if sample.bundleId == fixture.payload.descriptor.bundleId { delivered.fulfill() }
    }
    let failed = try await fixture.receiver.receive(fixture.index)
    XCTAssertTrue(failed.receipts.isEmpty)
    XCTAssertEqual(failed.retained.count, 1)
    await fixture.service.corruptDownloads(false)
    _ = try await fixture.receiver.readAccountCatalog(sentinel.answer)
    await fulfillment(of: [barrier], timeout: 2)
    let afterFailure = await log.values
    XCTAssertEqual(afterFailure.map(\.bundleId), [sentinelId])
    let recovered = try await fixture.receiver.receive(fixture.index)
    await fulfillment(of: [delivered], timeout: 2)
    await fixture.receiver.arrivalRemoveTransferObserver(token)
    let values = await log.values
    XCTAssertEqual(values.map(\.bundleId), [sentinelId, fixture.payload.descriptor.bundleId])
    XCTAssertEqual(recovered.receipts.count, 1)
  }

  func testDownloadBytesCannotBecomeHereWithoutActualPlacementReceipt() async throws {
    let directory = try scratch(), fixture = try await catalog(directory)
    let store = ReportStore(directory: directory), owner = store.owner(service: fixture.service)
    let samples = BackendArrivalTransferSamples(reporter: owner, lifetime: store.lifetime)
    addTeardownBlock { await samples.stop(); await owner.stopAndDrain() }
    await samples.record(sample(fixture.payload, direction: .download))
    try await samples.report(generation: fixture.index.generation, index: fixture.index, result: nil)
    let intermediate = try XCTUnwrap(store.reports.first)
    XCTAssertEqual(intermediate.direction, "download")
    XCTAssertTrue(intermediate.rows.allSatisfy { $0.arrivedBytes == .zero && $0.verifiedRoot == nil })
    let placed = try await fixture.receiver.receive(fixture.index)
    try await samples.report(generation: fixture.index.generation, index: fixture.index, result: placed)
    let final = try XCTUnwrap(store.reports.last?.rows.first)
    XCTAssertEqual(final.arrivedBytes.value, Int64(fixture.raw.count))
    XCTAssertNotNil(final.verifiedRoot)
    XCTAssertNotEqual(final.arrivedBytes.value, fixture.payload.descriptor.cipherBytes.value)
  }

  func testOffLegacyFreeAndAbsentOwnerChecksStayInertThroughRealSourceBatch() async throws {
    // The activation owner supplies these refusals. The wrapper must preserve them rather
    // than treating an unactivated source as a complete empty capture or synthesizing samples.
    for reason in ["off", "legacy", "free", "absent-owner"] {
      let calls = Calls(), reporting = BackendArrivalE2UploadReporting(changed: { await calls.status($0) })
      let batch = BackendArrivalSourceBatch(ports: reporting.wrapping(.init(check: { throw Failure.capture },
        known: { await calls.effect(); return [] }, capture: { _ in await calls.effect(); return [] },
        pack: { entries, _ in await calls.effect(); return entries }, publish: { _ in await calls.effect() })),
        sleep: { _ in throw CancellationError() })
      await batch.changed(.init(projectId: nil, kind: "memory"))
      await batch.retry()
      let effects = await calls.effects, statuses = await calls.statuses
      XCTAssertEqual(effects, 0, reason)
      XCTAssertTrue(statuses.isEmpty, reason)
      let state = await batch.state
      XCTAssertEqual(state, .failed(["memory"]), reason)
      await batch.stop()
      await reporting.stop()
    }
  }

  func testMeasuredOwnerRetainsRestrictedMCPRefusalAndHasNoAIBinRoute() async throws {
    let directory = try scratch(), fixture = try await catalog(directory)
    let store = ReportStore(directory: directory), owner = store.owner(service: fixture.service)
    let samples = BackendArrivalTransferSamples(reporter: owner, lifetime: store.lifetime)
    let reporting = try adapter(samples, lifetime: store.lifetime, index: { fixture.index })
    addTeardownBlock { await reporting.stop(); await samples.stop(); await owner.stopAndDrain() }
    let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .session, sessionID: "synthetic") },
      knownFolder: { _, _ in throw Failure.fixture }, session: { _, _ in throw Failure.fixture },
      runnableProject: { _, _ in throw Failure.fixture }, rpc: { _ in throw Failure.fixture },
      authorize: { _, _, _, _, _, _ in throw Failure.fixture }, record: { _, _, _, _ in throw Failure.fixture })
    let definitions = try owner.tools(access: access, requireUnrestricted: { _ in throw Failure.capture },
      perform: { _, _ in XCTFail("Restricted call performed a mutation") })
    try await reporting.recordTransfer(sample(fixture.payload))
    let status = try XCTUnwrap(definitions.first { $0.id == "cloud.arrival.status" })
    let call = BackendMCPCallContext(sessionID: "synthetic", machineID: "synthetic", projectRoot: nil, attended: false,
      allowedTools: [status.id], allowedTiers: [.read], cancellation: .init())
    do { _ = try await status.handler(call, .object([])); XCTFail("Restricted progress read") }
    catch Failure.capture {}
    XCTAssertEqual(store.fetches, 0)
    XCTAssertTrue(definitions.allSatisfy { !$0.id.lowercased().contains("bin") && !$0.id.lowercased().contains("purge") })
  }

  private func adapter(_ samples: BackendArrivalTransferSamples, lifetime: CloudArrivalWriteLifetime,
    index: @escaping @Sendable () async throws -> ArrivalVerifiedIndex?) throws -> BackendArrivalE2UploadReporting {
    try .init(changed: { _ in }, subject: Self.account, samples: samples, lifetime: lifetime, index: index)
  }

  private func sample(_ bundle: ArrivalSealedBundle? = nil, direction: ArrivalTransferSample.Direction = .upload,
    bytes: Int64? = nil, nanos: UInt64 = 9_000_000) -> ArrivalTransferSample {
    .init(direction: direction, bundleId: bundle?.descriptor.bundleId ?? Self.version, partNumber: 1,
      bytes: bytes ?? bundle?.descriptor.cipherBytes.value ?? 4096, elapsedNanoseconds: nanos)
  }

  private struct Catalog: Sendable {
    let payload: ArrivalSealedBundle
    let raw: Data
    let answer: ArrivalIndexAnswer
    let index: ArrivalVerifiedIndex
    let service: Service
    let receiver: CloudArrivalReceiver
  }
  private struct Unlock: ArrivalUnlockPort {
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
      guard storageClass == .brain, keyEpoch == 1 else { throw Failure.fixture }
      return ArrivalG86Tests.root
    }
  }
  private struct Trust: ArrivalReceiveTrustPort {
    let key: CloudPublicJWK
    func authorKey(deviceId: String) async throws -> CloudPublicJWK {
      guard deviceId == ArrivalG86Tests.device else { throw Failure.fixture }
      return key
    }
  }
  private struct Projection: ArrivalPlacementProjectionPort {
    let directory: URL
    func destination(entry: ArrivalEntry) throws -> ArrivalPlacementDestination { .init(root: directory, segments: [entry.recordId]) }
    func project(entry: ArrivalEntry, original: Read, write: Write) throws {
      try write(0, original(0, CloudArrivalBundle.readBufferBytes))
    }
    func normalizedHash(entry: ArrivalEntry, read: Read) throws -> String { CloudSecretsCrypto.hash(try read(0, CloudArrivalBundle.readBufferBytes)) }
  }
  private struct PlacementOwner: ArrivalPlacementOwnerPort {
    let lifetime: CloudArrivalWriteLifetime
    func withExclusivePlacement(entry: ArrivalEntry, destination: URL,
      operation: () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt {
      try lifetime.withMutation(operation)
    }
    func verify(entry: ArrivalEntry, destination: URL) throws -> Bool {
      try CloudSecretsCrypto.hash(Data(contentsOf: destination)) == entry.rawSha256
    }
  }
  private actor Bytes {
    var value = Data()
    func append(_ data: Data) { value.append(data) }
  }
  private actor Selection {
    var value: ArrivalVerifiedIndex?
    func set(_ value: ArrivalVerifiedIndex) { self.value = value }
  }
  private actor Calls {
    var effects = 0
    var statuses: [BackendArrivalE2UploadReporting.Status] = []
    func effect() { effects += 1 }
    func status(_ value: BackendArrivalE2UploadReporting.Status) { statuses.append(value) }
  }

  private func catalog(_ directory: URL, subject: String = account, project: String? = nil,
    empty: Bool = false, complete: Bool = true) async throws -> Catalog {
    let key = P256.Signing.PrivateKey(), publicKey = try CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation)
    let raw = Data(repeating: 23, count: 4096)
    let payload = try await sealed(subject: subject, bytes: raw, project: project, key: key)
    let manifest = ArrivalSlice(bundleId: payload.descriptor.bundleId, partNumber: 1, offset: .zero,
      length: try .init(Int64(raw.count)), sha256: CloudSecretsCrypto.hash(raw))
    let entry = ArrivalEntry(kind: "memory", recordId: "original", projectId: project, rootId: nil, versionId: Self.version,
      parents: [], originDeviceId: Self.device, modifiedAt: 1, storageClass: .brain, keyEpoch: 1, platforms: [.macos],
      payloadType: "file", payload: .init(.object([])), rawBytes: try .init(Int64(raw.count)),
      rawSha256: CloudSecretsCrypto.hash(raw), slices: [manifest])
    let entries = empty ? [] : [entry]
    let proof = try ArrivalWholeSetProof.records(entries)
    let branch = try ArrivalWholeSetProof.branches([.init(id: "memory", summary: proof)])
    let inventory = ArrivalInventory(complete: complete, items: try .init(proof.count), bytes: try .init(proof.bytes), root: branch.root,
      kinds: [.init(kind: "memory", items: try .init(proof.count), bytes: try .init(proof.bytes), root: proof.root)])
    let header = ArrivalIndexHeader(projectId: project, generation: try .init(1), parentGenerations: [.zero], scanComplete: complete,
      kindRoots: .init(.object([])), counts: .init(.object([])), bytes: try .init(proof.bytes))
    var lines = try CloudArrivalWire.encode(header) + Data([10])
    for entry in entries { lines += try CloudArrivalWire.encode(entry) + Data([10]) }
    let cipher = Bytes()
    let indexDescriptor = try await CloudArrivalBundle(context: .init(subject: subject, projectId: project, kind: "memory",
      storageClass: .brain, keyEpoch: 1, createdBy: Self.device, createdAt: 1, format: CloudArrivalWire.indexFormat)).sealIndex(
        rootKey: Self.root, signer: { CloudSecretsCrypto.encode(try key.signature(for: $0).rawRepresentation) },
        read: Self.reader(lines), validateLine: project == nil ? CloudArrivalReceiver.validateAccountCatalogLine : nil,
        emit: { _, bytes in await cipher.append(bytes) })
    let service = Service()
    await service.add(payload, author: publicKey)
    await service.add(.init(descriptor: indexDescriptor, ciphertext: await cipher.value), author: publicKey)
    let members: [ArrivalIndexMember] = empty ? [] : [try .init(bundleId: payload.descriptor.bundleId,
      descriptorHash: CloudArrivalWire.descriptorHash(payload.descriptor))]
    let draft = try ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: project == nil ? "account" : "project",
      projectId: project, parentGeneration: .zero, descriptorHash: CloudArrivalWire.descriptorHash(indexDescriptor),
      indexBundleIds: [indexDescriptor.bundleId], inventory: inventory, signature: "", members: members)
    let signature = CloudSecretsCrypto.encode(try key.signature(for: CloudArrivalWire.indexSignatureMessage(subject: subject, request: draft)).rawRepresentation)
    let answer = ArrivalIndexAnswer(requestId: draft.requestId, generation: try .init(1), descriptorHash: draft.descriptorHash,
      indexBundleIds: draft.indexBundleIds, inventory: inventory, createdBy: Self.device, signature: signature,
      members: members, publisherSignPublicJwk: publicKey, committedAt: 10)
    let destination = directory.appendingPathComponent("placed")
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let placement = CloudArrivalPlacement(subject: subject, projection: Projection(directory: destination),
      owner: PlacementOwner(lifetime: .init()), freeBytes: { _ in 1_000_000 })
    let parts = ArrivalReceiveTransport(transport: service, pump: ArrivalTransferPump(),
      cache: CloudArrivalJournal(directory: directory.appendingPathComponent("cache")))
    let receiver = CloudArrivalReceiver(subject: subject, parts: parts, trust: Trust(key: publicKey), unlock: Unlock(), placement: placement)
    let index = try await receiver.readIndex(answer, projectId: project)
    return .init(payload: payload, raw: raw, answer: answer, index: index, service: service, receiver: receiver)
  }

  private final class ReportStore: @unchecked Sendable {
    let lifetime = CloudArrivalWriteLifetime()
    private let lock = NSLock()
    private let key = P256.Signing.PrivateKey()
    private let file: URL
    private let signGate: Gate?
    private var submitted: [ArrivalProgressReport] = []
    private var fetchCount = 0
    private var failSubmit = false
    var reports: [ArrivalProgressReport] { lock.withLock { submitted } }
    var fetches: Int { lock.withLock { fetchCount } }
    var saved: Data? { try? Data(contentsOf: file) }
    init(directory: URL, signGate: Gate? = nil) {
      file = directory.appendingPathComponent("signed-progress.json")
      self.signGate = signGate
    }
    func failNextSubmission() { lock.withLock { failSubmit = true } }
    func verify(_ report: ArrivalProgressReport) throws {
      let signature = try P256.Signing.ECDSASignature(rawRepresentation: CloudSecretsCrypto.decode(report.signature))
      XCTAssertTrue(key.publicKey.isValidSignature(signature,
        for: try BackendArrivalW7Progress.signingBytes(subject: ArrivalG86Tests.account, report: report)))
    }
    func owner(service: Service) -> BackendArrivalW7Progress {
      BackendArrivalW7Progress(subject: ArrivalG86Tests.account, deviceId: ArrivalG86Tests.device, lifetime: lifetime,
        ports: .init(check: { try self.lifetime.check() }, fetch: { _, _, _ in
          self.lock.withLock { self.fetchCount += 1 }
          throw Failure.fixture
        }, presentation: { _ in .init() }, sign: { data in
          if let gate = self.signGate { await gate.hold() }
          return CloudSecretsCrypto.encode(try self.key.signature(for: data).rawRepresentation)
        }, submit: { report in
          try self.verify(report)
          return try self.lock.withLock {
            self.submitted.append(report)
            if self.failSubmit { self.failSubmit = false; throw Failure.submit }
            return .init(requestId: report.requestId, accepted: true, reportSeq: report.reportSeq, asOf: 1000)
          }
        }, save: { bytes in
          try bytes.write(to: self.file, options: .atomic)
          let handle = try FileHandle(forWritingTo: self.file)
          defer { try? handle.close() }
          try handle.synchronize()
        }, load: {
          guard FileManager.default.fileExists(atPath: self.file.path) else { return nil }
          return try Data(contentsOf: self.file)
        }, now: { 1000 }, descriptor: { try await service.descriptor(bundleId: $0) }))
    }
  }

  private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var ticks: UInt64 = 1_000_000
    private var milliseconds: Int64 = 100
    var now: UInt64 { lock.withLock { ticks } }
    var wall: Int64 { lock.withLock { milliseconds } }
    func advance(_ nanos: Int64, wall: Int64? = nil) {
      lock.withLock {
        ticks = nanos < 0 ? ticks - UInt64(-nanos) : ticks + UInt64(nanos)
        if let wall { milliseconds = wall }
      }
    }
  }
  private actor Samples {
    var values: [ArrivalTransferSample] = []
    func append(_ sample: ArrivalTransferSample) { values.append(sample) }
  }
  private actor Flag {
    var value = false
    func set() { value = true }
  }
  private actor Token {
    var value: UUID?
    func set(_ value: UUID) { self.value = value }
  }
  private actor Gate {
    private var entered = false
    private var opened = false
    private var cancelled = false
    private var entries: [CheckedContinuation<Void, Never>] = []
    private var cancellations: [CheckedContinuation<Void, Never>] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func hold() async {
      entered = true
      let ready = entries
      entries.removeAll()
      for waiter in ready { waiter.resume() }
      await withTaskCancellationHandler(operation: {
        if !opened { await withCheckedContinuation { waiting.append($0) } }
      }, onCancel: { Task { await self.cancel() } })
    }
    func waitForEntry() async { if !entered { await withCheckedContinuation { entries.append($0) } } }
    func waitForCancellation() async { if !cancelled { await withCheckedContinuation { cancellations.append($0) } } }
    private func cancel() {
      cancelled = true
      let ready = cancellations
      cancellations.removeAll()
      for waiter in ready { waiter.resume() }
    }
    func release() {
      opened = true
      let ready = waiting
      waiting.removeAll()
      for waiter in ready { waiter.resume() }
    }
  }

  /// A service port, never a production supplier. Real journals/bundles/receiver/W7 own all
  /// persistence, signature checks, placement and reporting exercised above and below.
  private actor Service: ArrivalTransportPort {
    enum Damage: CaseIterable, Equatable, Sendable { case upload, part, length, hash, etag }
    enum Mode: Sendable { case normal, failPut, losePutReply, expireAtFinish, loseFinishReply, receipt(Damage) }
    private struct Upload {
      let descriptor: ArrivalDescriptor
      let id: String
      var receipts: [Int: ArrivalStoredPart] = [:]
      var receipt: ArrivalBundleReceipt?
    }
    private var uploads: [String: Upload] = [:]
    private var stored: [String: [Data]] = [:]
    private var available: [String: ArrivalSealedBundle] = [:]
    private var authors: [String: CloudPublicJWK] = [:]
    private var mode = Mode.normal
    private var clock: Clock?
    private var advance: Int64 = 9_000_000
    private var changeWall = false
    private var putGate: Gate?
    private var finishGate: Gate?
    private var corrupt = false
    var attempts = 0
    var downloads: [String: Int] = [:]
    func setClock(_ value: Clock) { clock = value }
    func setAdvance(_ value: Int64) { advance = value }
    func changeWallDuringPut() { changeWall = true }
    func configure(_ value: Mode) { mode = value }
    func holdPut(_ gate: Gate) { putGate = gate }
    func holdFinish(_ gate: Gate) { finishGate = gate }
    func corruptDownloads(_ value: Bool) { corrupt = value }
    func puts(_ id: String) -> Int { stored[id]?.count ?? 0 }
    func bodies(_ id: String) -> [Data] { stored[id] ?? [] }
    func add(_ bundle: ArrivalSealedBundle, author: CloudPublicJWK) {
      available[bundle.descriptor.bundleId] = bundle
      authors[bundle.descriptor.bundleId] = author
    }
    private func content() -> ([String: ArrivalSealedBundle], [String: CloudPublicJWK]) { (available, authors) }
    func absorb(_ other: Service) async {
      let (bundles, keys) = await other.content()
      available.merge(bundles) { _, incoming in incoming }
      authors.merge(keys) { _, incoming in incoming }
    }
    func start(_ request: ArrivalStartRequest) throws -> ArrivalStartAnswer {
      let id = request.descriptor.bundleId
      if uploads[id] == nil { uploads[id] = Upload(descriptor: request.descriptor, id: UUID().uuidString.lowercased()) }
      let upload = try XCTUnwrap(uploads[id])
      guard upload.descriptor == request.descriptor else { throw Failure.fixture }
      return try .init(requestId: request.requestId, bundleId: id, uploadId: upload.id,
        descriptorHash: CloudArrivalWire.descriptorHash(request.descriptor), expiresAt: 100_000,
        parts: request.descriptor.parts.map { .init(n: $0.n, putTicket: "opaque", expiresAt: 100_000) })
    }
    func put(uploadId: String, part: ArrivalPart, ciphertext: Data, ticket: ArrivalTransferTicket) async throws -> ArrivalPartReceipt {
      attempts += 1
      if let putGate { await putGate.hold(); self.putGate = nil }
      clock?.advance(advance, wall: changeWall ? -1000 : nil)
      if case .failPut = mode { mode = .normal; throw URLError(.networkConnectionLost) }
      guard let id = uploads.first(where: { $0.value.id == uploadId })?.key,
        ticket.n == part.n, ticket.method == "PUT", CloudSecretsCrypto.hash(ciphertext) == part.sha256 else { throw Failure.fixture }
      stored[id, default: []].append(ciphertext)
      let storedPart = ArrivalStoredPart(n: part.n, bytes: part.bytes, sha256: part.sha256, etag: "sealed", storedAt: 1)
      uploads[id]?.receipts[part.n] = storedPart
      if case .losePutReply = mode { mode = .normal; throw URLError(.networkConnectionLost) }
      let damage: Damage?
      if case .receipt(let value) = mode { damage = value; mode = .normal } else { damage = nil }
      return .init(requestId: UUID().uuidString.lowercased(), uploadId: damage == .upload ? UUID().uuidString.lowercased() : uploadId,
        partNumber: damage == .part ? part.n + 1 : part.n, bytes: damage == .length ? .zero : part.bytes,
        sha256: damage == .hash ? String(repeating: "a", count: 64) : part.sha256,
        etag: damage == .etag ? "" : "sealed", storedAt: 1)
    }
    func initialTicket(_ part: ArrivalStartPart) async throws -> ArrivalTransferTicket {
      clock?.advance(200_000_000)
      return .init(n: part.n, url: "https://synthetic.invalid/part", method: "PUT", headers: [:], expiresAt: part.expiresAt)
    }
    func tickets(bundleId: String, request: ArrivalTicketsRequest) throws -> ArrivalTicketsAnswer {
      .init(requestId: request.requestId, tickets: request.partNumbers.map {
        .init(n: $0, url: "https://synthetic.invalid/" + bundleId, method: request.direction == "upload" ? "PUT" : "GET",
          headers: [:], expiresAt: 100_000)
      })
    }
    func status(bundleId: String, cursor: ArrivalCounter?) throws -> ArrivalStatusAnswer {
      let upload = try XCTUnwrap(uploads[bundleId])
      return try .init(requestId: UUID().uuidString.lowercased(), bundleId: bundleId, uploadId: upload.id,
        descriptorHash: CloudArrivalWire.descriptorHash(upload.descriptor), state: upload.receipt == nil ? "open" : "committed",
        expiresAt: 100_000, parts: upload.receipts.values.sorted { $0.n < $1.n }, nextCursor: nil, receipt: upload.receipt)
    }
    func finish(bundleId: String, request: ArrivalFinishRequest) async throws -> ArrivalFinishAnswer {
      if let finishGate { await finishGate.hold(); self.finishGate = nil }
      let upload = try XCTUnwrap(uploads[bundleId])
      guard upload.receipts.count == upload.descriptor.parts.count else { throw Failure.fixture }
      if case .expireAtFinish = mode {
        mode = .normal
        uploads[bundleId] = nil
        throw ArrivalFailure.remote(status: 410, detail: .init(code: "upload_expired", retryable: false, requestId: request.requestId))
      }
      let receipt = ArrivalBundleReceipt(bundleId: bundleId, descriptorHash: request.descriptorHash,
        cipherBytes: upload.descriptor.cipherBytes, partsRoot: request.partsRoot, committedAt: 10, sequence: try .init(1))
      uploads[bundleId]?.receipt = receipt
      if case .loseFinishReply = mode { mode = .normal; throw URLError(.networkConnectionLost) }
      return .init(requestId: request.requestId, bundleId: bundleId, descriptorHash: receipt.descriptorHash,
        cipherBytes: receipt.cipherBytes, partsRoot: receipt.partsRoot, committedAt: receipt.committedAt, sequence: receipt.sequence)
    }
    func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
      let bundle = try XCTUnwrap(available[bundleId]), key = try XCTUnwrap(authors[bundleId])
      return try .init(requestId: UUID().uuidString.lowercased(), descriptorHash: CloudArrivalWire.descriptorHash(bundle.descriptor),
        descriptor: bundle.descriptor, authorSignPublicJwk: key)
    }
    func download(part: ArrivalPart, ticket: ArrivalTransferTicket) throws -> Data {
      let id = try XCTUnwrap(URL(string: ticket.url)?.lastPathComponent)
      let bundle = try XCTUnwrap(available[id])
      guard ticket.method == "GET", part == bundle.descriptor.parts.first else { throw Failure.fixture }
      downloads[id, default: 0] += 1
      var bytes = bundle.ciphertext
      if corrupt { bytes[bytes.startIndex] ^= 1 }
      return bytes
    }
    func capabilities() async throws -> ArrivalCapabilityState { throw Failure.fixture }
    func publishIndex(_ request: ArrivalPublishIndexRequest) async throws -> ArrivalIndexPublished { throw Failure.fixture }
    func readIndex(scope: String, projectId: String?, generation: ArrivalCounter?) async throws -> ArrivalIndexAnswer { throw Failure.fixture }
    func changes(after: ArrivalCounter, limit: Int) async throws -> ArrivalChangesAnswer { throw Failure.fixture }
    func progress(deviceId: String, generation: ArrivalCounter?, cursor: String?) async throws -> ArrivalProgressSnapshot { throw Failure.fixture }
    func progress(_ report: ArrivalProgressReport) async throws -> ArrivalProgressAccepted { throw Failure.fixture }
    func escrow(_ request: ArrivalEscrowRequest) async throws -> ArrivalEscrowAnswer { throw Failure.fixture }
    func release(_ request: ArrivalReleaseRequest) async throws -> ArrivalReleaseAnswer { throw Failure.fixture }
    func ack(_ request: ArrivalAckRequest) async throws -> ArrivalAckAnswer { throw Failure.fixture }
    func policy(_ request: ArrivalPolicyRequest) async throws -> ArrivalPolicyAnswer { throw Failure.fixture }
  }
}
