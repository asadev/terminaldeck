import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Written only. All ports below use scratch files, synthetic identities and local event streams.
final class ArrivalG64Tests: XCTestCase, @unchecked Sendable {
  func testCaptureRetainsExactOpaqueBytesAndOriginalBeforeReturning() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let adapter = try await f.adapter()
    let cut = try await f.capture(adapter)
    let record = try XCTUnwrap(cut.records.first)
    XCTAssertTrue(cut.complete)
    XCTAssertEqual(try Data(contentsOf: f.retained(record)), f.bytes)
    XCTAssertEqual(record.original, try f.source.original)
    XCTAssertEqual(f.log.values.filter { $0 == "capture-close" }.count, 1)
    await adapter.stop()
  }

  func testOriginalSurvivesTheSignedPayloadRoundTrip() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let record = try await f.record()
    let decoded = try BackendArrivalChats.decode(record.entry())
    XCTAssertEqual(decoded, record)
    XCTAssertEqual(decoded.original?.parents, try f.source.original?.parents)
    XCTAssertEqual(decoded.original?.originDeviceId, try f.source.original?.originDeviceId)
  }

  func testLegacyPayloadWithoutOriginalStillDecodes() async throws {
    let f = try G64Fixture(original: false)
    defer { f.remove() }
    let record = try await f.record()
    XCTAssertNil(try BackendArrivalChats.decode(record.entry()).original)
  }

  func testMixedHomeFailurePreservesKnownHeadsAndCapturesHealthyHome() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let known = Self.failedHome(try await f.record())
    let adapter = try await f.adapter(failedHome: true)
    let cut = try await f.capture(adapter, previous: [known])
    XCTAssertFalse(cut.complete)
    XCTAssertTrue(cut.records.contains(known))
    XCTAssertEqual(Set(cut.records.map(\.recordId)), ["failed-record", "g64-record"])
    XCTAssertEqual(try Data(contentsOf: f.retained(known)), f.bytes)
    await adapter.stop()
  }

  func testTrueZeroRequiresExplicitCompleteOwnerFact() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let adapter = try await f.adapter(empty: true)
    let cut = try await f.capture(adapter)
    XCTAssertTrue(cut.complete)
    XCTAssertTrue(cut.records.isEmpty)
    await adapter.stop()
  }

  func testMissingEvidenceCannotBecomeCompleteZero() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let adapter = try await f.adapter(empty: true, omitEvidence: true)
    await rejects { try await f.capture(adapter) }
    await adapter.stop()
  }

  func testIncompleteInventoryCannotBecomeCompleteFromFacts() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let adapter = try await f.adapter(inventoryComplete: false)
    let cut = try await f.capture(adapter)
    XCTAssertFalse(cut.complete)
    XCTAssertEqual(cut.records.count, 1)
    await adapter.stop()
  }

  func testChangedOriginalRetainsKnownHeadAndClosesPin() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let known = try await f.record()
    let adapter = try await f.adapter(changed: true)
    let cut = try await f.capture(adapter, previous: [known])
    XCTAssertFalse(cut.complete)
    XCTAssertEqual(cut.records, [known])
    XCTAssertEqual(cut.waiting, [try f.source.recordId])
    XCTAssertTrue(f.log.values.contains("capture-close"))
    await adapter.stop()
  }

  func testKeeperRefusalPreventsPublishingANewHead() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let adapter = try await f.adapter(retainFails: true)
    let cut = try await f.capture(adapter)
    XCTAssertFalse(cut.complete)
    XCTAssertTrue(cut.records.isEmpty)
    XCTAssertEqual(cut.waiting, [try f.source.recordId])
    await adapter.stop()
  }

  func testUnchangedHeadStillHandsBytesToKeeper() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let known = try await f.record()
    let adapter = try await f.adapter()
    let cut = try await f.capture(adapter, previous: [known])
    XCTAssertEqual(cut.records, [known])
    XCTAssertTrue(f.log.values.contains("retained"))
    await adapter.stop()
  }

  func testNativePlacementRetainsBeforeCommitAndReopensBytes() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let record = try await f.record(), adapter = try await f.adapter()
    let ports = try await adapter.ports()
    let result = try await BackendArrivalChats.place(record, ports: ports.placement)
    guard case .verified = result else { return XCTFail("Native placement must verify") }
    XCTAssertEqual(try Data(contentsOf: f.destination), f.bytes)
    let events = f.log.values
    XCTAssertLessThan(try XCTUnwrap(events.firstIndex(of: "retained")), try XCTUnwrap(events.firstIndex(of: "commit")))
    XCTAssertEqual(events.filter { $0 == "receive-release" }.count, 1)
    XCTAssertLessThan(try XCTUnwrap(events.firstIndex(of: "commit")), try XCTUnwrap(events.firstIndex(of: "authored")))
    await adapter.stop()
  }

  func testLocalNotHereNeverOpensRawOrRetainsIt() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let record = try await f.record(), adapter = try await f.adapter(absent: true)
    let ports = try await adapter.ports()
    let result = try await BackendArrivalChats.place(record, ports: ports.placement)
    guard case .intentionallyAbsent = result else { return XCTFail("Local mark must remain authoritative") }
    XCTAssertFalse(f.log.values.contains("receive-open"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.destination.path))
    await adapter.stop()
  }

  func testReadbackMismatchFailsAndReleasesReceive() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let record = try await f.record(), adapter = try await f.adapter(badReadback: true)
    let ports = try await adapter.ports()
    await rejects { try await BackendArrivalChats.place(record, ports: ports.placement) }
    XCTAssertEqual(f.log.values.filter { $0 == "receive-release" }.count, 1)
    await adapter.stop()
  }

  func testCorruptSliceCannotReachNativeCommit() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let record = try await f.record(), adapter = try await f.adapter(corruptFetch: true)
    let ports = try await adapter.ports()
    let result = try await BackendArrivalChats.place(record, ports: ports.placement)
    guard case .retry(let parts) = result else { return XCTFail("Bad bytes require their exact parts again") }
    XCTAssertEqual(parts.count, 1)
    XCTAssertFalse(f.log.values.contains("commit"))
    XCTAssertEqual(f.log.values.filter { $0 == "receive-release" }.count, 1)
    await adapter.stop()
  }

  func testAccountRevocationAtFinalNativeCommitPreservesDestination() async throws {
    try await finalFence(account: true)
  }

  func testAttachmentCancellationAtFinalNativeCommitPreservesDestination() async throws {
    try await finalFence(account: false)
  }

  func testStopClosesEscapedRawPinAndIsIdempotent() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let adapter = try await f.adapter(), ports = try await adapter.ports()
    let raw = try ports.capture.open(f.source)
    XCTAssertEqual(try raw.read(0, 4), f.bytes.prefix(4))
    await adapter.stop()
    await adapter.stop()
    XCTAssertThrowsError(try raw.read(0, 4))
    raw.close()
    XCTAssertEqual(f.log.values.filter { $0 == "capture-close" }.count, 1)
  }

  func testActualFileDescriptorIsClosedEvenWhenRawEscapes() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    try await f.prepare()
    let raw = try BackendArrivalChats.open(f.source)
    raw.close()
    XCTAssertThrowsError(try raw.read(0, 1))
    XCTAssertThrowsError(try raw.unchanged())
    raw.close()
  }

  func testReceiveHandleDrainsOnceAfterStopAndLateRelease() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let record = try await f.record(), adapter = try await f.adapter()
    let ports = try await adapter.ports()
    let raw = try await ports.placement.raw(record)
    await adapter.stop()
    await raw.release()
    XCTAssertEqual(f.log.values.filter { $0 == "receive-release" }.count, 1)
    XCTAssertThrowsError(try raw.read(0, 1))
    XCTAssertThrowsError(try raw.write(0, Data([1])))
  }

  func testObservationUsesActualStreamAndCancelsExactlyOnce() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let adapter = try await f.adapter(), observation = try await adapter.observe()
    var iterator = observation.events.makeAsyncIterator()
    f.events.continuation.yield(.sourceChanged("chats"))
    guard case .sourceChanged("chats")? = await iterator.next() else { return XCTFail("Owner event missing") }
    await observation.cancel()
    await adapter.stop()
    XCTAssertEqual(f.log.values.filter { $0 == "unsubscribe" }.count, 1)
  }

  func testStopDrainsObservationAcquiredAfterCancellation() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let gate = G64Gate(), adapter = try await f.adapter(observeGate: gate)
    let opening = Task { try await adapter.observe() }
    await gate.waitUntilEntered()
    f.authority.stop()
    let stopping = Task { await adapter.stop() }
    await gate.open()
    await rejects { try await opening.value }
    await stopping.value
    XCTAssertEqual(f.log.values.filter { $0 == "unsubscribe" }.count, 1)
  }

  func testStopDrainsReceiveAcquiredAfterCancellation() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let record = try await f.record(), gate = G64Gate(), adapter = try await f.adapter(receiveGate: gate)
    let ports = try await adapter.ports()
    let opening = Task { try await ports.placement.raw(record) }
    await gate.waitUntilEntered()
    f.authority.stop()
    let stopping = Task { await adapter.stop() }
    await gate.open()
    await rejects { try await opening.value }
    await stopping.value
    XCTAssertEqual(f.log.values.filter { $0 == "receive-release" }.count, 1)
  }

  func testCaptureCancellationDrainsActualStoreAndPin() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let gate = G64Gate(), adapter = try await f.adapter(storeGate: gate)
    let capture = Task { try await f.capture(adapter) }
    await gate.waitUntilEntered()
    capture.cancel()
    await gate.open()
    await rejects { try await capture.value }
    await adapter.stop()
    XCTAssertEqual(f.log.values.filter { $0 == "capture-close" }.count, 1)
    XCTAssertFalse(f.log.values.contains("retained"))
  }

  func testReceiveCancellationDrainsFetchWithoutNativeCommit() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let record = try await f.record(), gate = G64Gate(), adapter = try await f.adapter(fetchGate: gate)
    let ports = try await adapter.ports()
    let receiving = Task { try await BackendArrivalChats.place(record, ports: ports.placement) }
    await gate.waitUntilEntered()
    receiving.cancel()
    await gate.open()
    await rejects { try await receiving.value }
    XCTAssertFalse(f.log.values.contains("commit"))
    XCTAssertEqual(f.log.values.filter { $0 == "receive-release" }.count, 1)
    await adapter.stop()
  }

  func testMismatchedOriginalCannotBePublishedOrReplaceKnownHead() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let record = try await f.record(), adapter = try await f.adapter(wrongOriginal: true)
    let cut = try await f.capture(adapter, previous: [record])
    XCTAssertFalse(cut.complete)
    XCTAssertEqual(cut.records, [record])
    XCTAssertFalse(f.log.values.contains("retained"))
    await adapter.stop()
  }

  func testNoAIBinReadReachesManualOwner() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let adapter = try await f.adapter()
    do {
      _ = try await adapter.manualAccess(allowBin: false)
      XCTFail("An AI cannot acquire manual access")
    } catch let error as BackendArrivalW8Delete.Failure { XCTAssertEqual(error, .manualOnly) }
    XCTAssertFalse(f.log.values.contains("manual"))
    await adapter.stop()
  }

  func testPersonManualMapsUseSameOwnerAndStopFence() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let adapter = try await f.adapter(), manual = try await adapter.manualAccess(allowBin: true)
    let owners = try await manual.owners()
    XCTAssertEqual(Set(owners.keys), ["raw-chats"])
    await adapter.stop()
    await rejects { try await manual.owners() }
  }

  func testRawKeeperHandoffRetainsBeforeVerifiedOriginalRemoval() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let adapter = try await f.adapter(), cut = try await f.capture(adapter)
    let record = try XCTUnwrap(cut.records.first), keeper = try await adapter.deletionOwner()
    let answer = try await keeper.arrivalW8Perform(.removeVerified(try f.removal(record), f.intent,
      try .init(7), 1000), lease: .init(account: f.account, attachment: f.attachment))
    guard case .done = answer else { return XCTFail("Raw keeper removal did not finish") }
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.sourceURL.path))
    XCTAssertEqual(try Data(contentsOf: f.retained(record)), f.bytes)
    // Fresh keeper uses the same scratch custody; no process-local success substitutes for bytes.
    let recovered = G64Keeper(root: f.root, source: f.sourceURL)
    let recoveredBytes = try await recovered.retainedBytes(record)
    XCTAssertEqual(recoveredBytes, f.bytes)
    await adapter.stop()
  }

  func testWrongReceiptDoesNotRemoveOriginal() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let record = try await f.record(), keeper = f.keeper
    await rejects { try await keeper.arrivalW8Perform(.removeVerified(try f.removal(record), f.intent,
      try .init(8), 1000), lease: .init(account: f.account, attachment: f.attachment)) }
    XCTAssertEqual(try Data(contentsOf: f.sourceURL), f.bytes)
  }

  func testMissingRawKeeperIsUnavailableInsteadOfAnEmptyOwner() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let adapter = try await f.adapter(includeKeeper: false)
    await rejects { try await adapter.deletionOwner() }
    await adapter.stop()
  }

  func testOffAndFreeAdmissionRefusesBeforeAnyOwnerIO() throws {
    let lifetime = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW4AI.Authority(subject: "account", deviceId: G64Fixture.device,
      lifetime: lifetime, check: {})
    // Three expanded cases: off, free, and off plus free (legacy has no enabled advertisement).
    for (enabled, entitled) in [(false, true), (true, false), (false, false)] {
      XCTAssertThrowsError(try BackendArrivalChats.admit(enabled: enabled, storageEntitled: entitled,
        subject: "account", lifetime: lifetime, authority: authority))
    }
  }

  func testAdmissionRequiresExactAccountAndLifetime() throws {
    let lifetime = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW4AI.Authority(subject: "account", deviceId: G64Fixture.device,
      lifetime: lifetime, check: {})
    XCTAssertNoThrow(try BackendArrivalChats.admit(enabled: true, storageEntitled: true,
      subject: "account", lifetime: lifetime, authority: authority))
    XCTAssertThrowsError(try BackendArrivalChats.admit(enabled: true, storageEntitled: true,
      subject: "foreign", lifetime: lifetime, authority: authority))
    XCTAssertThrowsError(try BackendArrivalChats.admit(enabled: true, storageEntitled: true,
      subject: "account", lifetime: .init(), authority: authority))
  }

  func testRangeReaderRejectsInvalidCoordinatesAndBoundsLargeRequests() async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let adapter = try await f.adapter(), ports = try await adapter.ports()
    let raw = try ports.capture.open(f.source)
    XCTAssertThrowsError(try raw.read(-1, 1))
    XCTAssertThrowsError(try raw.read(0, -1))
    XCTAssertEqual(try raw.read(0, Int.max), f.bytes)
    raw.close()
    await adapter.stop()
  }

  private static func failedHome(_ r: BackendArrivalChats.Record) -> BackendArrivalChats.Record {
    .init(recordId: "failed-record", sourceId: "failed-home", homeId: "failed-home", provider: r.provider,
      profileId: r.profileId, profileIds: r.profileIds, conversationId: r.conversationId, name: r.name,
      projectId: r.projectId, workingDirectory: r.workingDirectory, sourceFormat: r.sourceFormat, layout: r.layout,
      byteLength: r.byteLength, rawSha256: r.rawSha256, normalizedSha256: r.normalizedSha256,
      prefixHash: r.prefixHash, appendOffset: r.appendOffset, links: r.links, pathMap: r.pathMap, ranges: r.ranges,
      versionId: r.versionId, parents: r.parents, originDeviceId: r.originDeviceId, modifiedAt: r.modifiedAt,
      keyEpoch: r.keyEpoch, original: r.original)
  }

  private func finalFence(account: Bool) async throws {
    let f = try G64Fixture()
    defer { f.remove() }
    let record = try await f.record(), gate = G64Gate(), adapter = try await f.adapter(commitGate: gate)
    let ports = try await adapter.ports()
    let placing = Task { try await BackendArrivalChats.place(record, ports: ports.placement) }
    await gate.waitUntilEntered()
    if account { f.account.invalidate() } else { f.authority.stop() }
    await gate.open()
    await rejects { try await placing.value }
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.destination.path))
    XCTAssertEqual(try Data(contentsOf: f.retained(record)), f.bytes)
    await adapter.stop()
  }

  private func rejects<T: Sendable>(_ body: @Sendable () async throws -> T,
    file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await body(); XCTFail("Expected refusal", file: file, line: line) }
    catch {}
  }
}

private final class G64Fixture: @unchecked Sendable {
  static let device = "64000000-0000-4000-8000-000000000001"
  static let version = "64000000-0000-4000-8000-000000000002"
  let root: URL
  let sourceURL: URL
  let destination: URL
  let bytes = Data([0, 255, 13, 10, 123, 125, 10, 7])
  let account: CloudArrivalWriteLifetime
  let attachment = CloudArrivalWriteLifetime()
  let log = G64Log()
  let events = AsyncStream<BackendArrivalW4AI.Event>.makeStream()
  let keeper: G64Keeper
  var source: BackendArrivalChats.Source {
    get throws {
      guard let value = sourceValue else { throw CloudFailure.unavailable }
      return value
    }
  }
  private var sourceValue: BackendArrivalChats.Source?
  let includeOriginal: Bool
  var authority: BackendArrivalW4AI.Authority {
    authorityValue
  }
  private let authorityValue: BackendArrivalW4AI.Authority
  var intent: CloudDeleteIntent {
    .init(place: "raw", scope: .everywhere, by: .ai, mac: Self.device,
      session: "synthetic-session", agent: "synthetic-agent", at: 1000,
      group: "64000000-0000-4000-8000-000000000006")
  }

  init(original: Bool = true) throws {
    let root = Bundle(for: ArrivalG64Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g64-" + UUID().uuidString)
    let sourceURL = root.appendingPathComponent("provider/sessions/raw.bin")
    self.root = root
    self.sourceURL = sourceURL
    destination = root.appendingPathComponent("native/sessions/raw.bin")
    includeOriginal = original
    let lifetime = CloudArrivalWriteLifetime()
    account = lifetime
    authorityValue = .init(subject: "g64-synthetic-account", deviceId: Self.device, lifetime: lifetime, check: {})
    keeper = G64Keeper(root: root, source: sourceURL)
    try FileManager.default.createDirectory(at: sourceURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try bytes.write(to: sourceURL)
  }
  func remove() { try? FileManager.default.removeItem(at: root) }
  func retained(_ record: BackendArrivalChats.Record) -> URL {
    root.appendingPathComponent("retained/" + record.versionId + ".bytes")
  }
  func removal(_ record: BackendArrivalChats.Record) throws -> ArrivalEntry {
    try record.entry(removed: .init(intentId: "64000000-0000-4000-8000-000000000007", by: intent.by.rawValue,
      at: intent.at, scope: intent.scope.rawValue, mac: intent.mac, session: intent.session,
      agent: intent.agent, group: intent.group, place: CloudValue(.string(intent.place))))
  }
  func paths() throws -> BackendArrivalPaths {
    try .init(anchors: [.init(identity: PortablePath(anchor: .home), localPath: root.path),
      .init(identity: PortablePath(anchor: .deck), localPath: root.appendingPathComponent("deck").path)],
      inspect: { _ in .missing }, entries: { _ in [] })
  }
  func prepare() async throws {
    guard sourceValue == nil else { return }
    let cursor = try CloudConversationEnumerator(roots: [.init(sourceID: "g64-home", profileID: "inactive",
      provider: .codex, directory: sourceURL.deletingLastPathComponent(), relativePrefix: "sessions")])
    guard let file = try await cursor.next() else { throw CloudFailure.unavailable }
    let original = includeOriginal ? try BackendArrivalChats.Original(versionId: Self.version,
      parents: ["64000000-0000-4000-8000-000000000003"], originDeviceId: Self.device,
      modifiedAt: 1, keyEpoch: 1, rawSha256: CloudSyncBytes.hash(bytes), byteLength: Int64(bytes.count)) : nil
    sourceValue = try .init(recordId: "g64-record", homeId: "g64-home", file: file,
      conversationId: "64000000-0000-4000-8000-000000000004", workingDirectory: PortablePath(anchor: .home),
      format: .opaque, layout: "sessions/raw.bin", original: original)
  }
  func record() async throws -> BackendArrivalChats.Record {
    try await prepare()
    let source = try source
    let cut = try await BackendArrivalChats.capture(previous: [], by: Self.device, keyEpoch: 1,
      ports: .init(paths: paths(), inventory: { .init(sources: [source], complete: true) },
        disposition: { _ in .active }, store: { _, _, raw, offset, count, hash in
          try Self.slice(raw, offset, count, hash)
        }))
    guard let record = cut.records.first else { throw CloudFailure.unavailable }
    return record
  }
  func capture(_ adapter: BackendArrivalChats.Adapter, previous: [BackendArrivalChats.Record] = []) async throws -> BackendArrivalChats.Snapshot {
    let ports = try await adapter.ports()
    return try await BackendArrivalChats.capture(previous: previous, by: Self.device, keyEpoch: 1, ports: ports.capture)
  }
  static func slice(_ raw: BackendArrivalChats.Raw, _ offset: Int64, _ count: Int, _ hash: String) throws -> ArrivalSlice {
    let checked = try BackendArrivalChatPaths.digest(length: Int64(count), read: { try raw.read(offset + $0, $1) })
    guard checked.sha256 == hash, try raw.unchanged() else { throw CloudFailure.checksumMismatch }
    return try .init(bundleId: "64000000-0000-4000-8000-000000000005", partNumber: 1,
      offset: .init(0), length: .init(Int64(count)), sha256: hash)
  }
  func adapter(failedHome: Bool = false, empty: Bool = false, omitEvidence: Bool = false,
    inventoryComplete: Bool = true, changed: Bool = false, wrongOriginal: Bool = false, retainFails: Bool = false,
    absent: Bool = false, badReadback: Bool = false, corruptFetch: Bool = false,
    includeKeeper: Bool = true, observeGate: G64Gate? = nil, receiveGate: G64Gate? = nil,
    storeGate: G64Gate? = nil, commitGate: G64Gate? = nil, fetchGate: G64Gate? = nil) async throws -> BackendArrivalChats.Adapter {
    try await prepare()
    let captured = try source
    let original: BackendArrivalChats.Original?
    if wrongOriginal {
      original = try .init(versionId: Self.version, parents: [], originDeviceId: Self.device,
        modifiedAt: 1, keyEpoch: 1, rawSha256: CloudSyncBytes.hash(Data("different".utf8)), byteLength: Int64(bytes.count))
    } else { original = captured.original }
    let source = BackendArrivalChats.Source(recordId: captured.recordId, homeId: captured.homeId, file: captured.file,
      conversationId: captured.conversationId, workingDirectory: captured.workingDirectory,
      format: captured.format, layout: captured.layout, original: original)
    let paths = try paths(), bytes = bytes, log = log, authority = authority,
      keeper = keeper, destination = destination, events = events
    let native = try G64File(root.appendingPathComponent("receive.bytes"))
    let capture = BackendArrivalChats.CapturePorts(paths: paths,
      inventory: { .init(sources: empty ? [] : [source], complete: inventoryComplete) },
      disposition: { _ in .active }, open: { source in
        let raw = try BackendArrivalChats.open(source)
        return .init(length: raw.length, read: raw.read, unchanged: {
          guard !changed else { return false }
          return try raw.unchanged()
        },
          close: { raw.close(); log.append("capture-close") })
      }, store: { _, _, raw, offset, count, hash in
        if let storeGate { await storeGate.enter() }
        try Task.checkCancellation()
        return try Self.slice(raw, offset, count, hash)
      })
    let home = try PortablePath(anchor: .home, segments: ["native"])
    let branch = try PortablePath(anchor: .home, segments: ["branch"])
    let placement = BackendArrivalChats.PlacePorts(paths: paths, disposition: { _ in
      absent ? .notOnThisDevice : .required
    }, target: { _ in .init(home: home, branchHome: branch, localHead: nil, revision: "g64-native-revision") },
      raw: { _ in
        log.append("receive-open")
        if let receiveGate { await receiveGate.enter() }
        return .init(read: native.read, write: native.write, fetch: { _ in
          if let fetchGate { await fetchGate.enter() }
          try Task.checkCancellation()
          return corruptFetch ? Data("wrong".utf8) : bytes
        }, release: { log.append("receive-release") })
      }, retain: { _ in log.append("native-retain") }, commit: { plan in
        if let commitGate { await commitGate.enter() }
        try authority.withMutation {
          guard plan.expectedRevision == "g64-native-revision" else { throw CloudFailure.unavailable }
          try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
          try plan.raw.read(0, bytes.count).write(to: destination, options: .atomic)
          log.append("commit")
        }
      }, readBack: { _ in
        let reopened = try Data(contentsOf: destination)
        return .init(normalizedSha256: badReadback ? String(repeating: "0", count: 64) : CloudSyncBytes.hash(reopened), resumeFound: true)
      })
    return .init(authority: authority, capture: capture, placement: placement,
      expectedSourceIds: failedHome ? ["g64-home", "failed-home"] : ["g64-home"], evidence: {
        if omitEvidence { return [] }
        var facts = [BackendArrivalDelegatedEvidence.Fact(sourceId: "g64-home", kind: "chats", projectId: nil,
          coverage: .complete(items: empty ? 0 : 1, bytes: empty ? 0 : Int64(bytes.count), root: CloudSyncBytes.hash(bytes)))]
        if failedHome { facts.append(.init(sourceId: "failed-home", kind: "chats", projectId: nil, coverage: .failed(code: "unreadable"))) }
        return facts
      }, observe: {
        if let observeGate { await observeGate.enter() }
        return .init(events: events.stream, cancel: { log.append("unsubscribe"); events.continuation.finish() })
      }, retain: { record, raw in
        if retainFails { throw CloudFailure.unavailable }
        try await keeper.keep(record, raw: raw)
        let original = ArrivalPinnedRangeStage.Original(sourceId: record.sourceId, originalId: record.versionId,
          rawBytes: record.byteLength, rawSha256: record.rawSha256, storageClass: .brain, keyEpoch: record.keyEpoch)
        try await keeper.retainOriginal(record.entry(), original: original)
        log.append("retained")
        return original
      }, register: { _, _ in log.append("authored") }, manual: {
        log.append("manual")
        return .init(owners: { ["raw-chats": keeper] })
      }, keeper: includeKeeper ? keeper : nil)
  }
}

private final class G64Log: @unchecked Sendable {
  private let lock = NSLock()
  private var entries: [String] = []
  var values: [String] { lock.lock(); defer { lock.unlock() }; return entries }
  func append(_ value: String) { lock.lock(); defer { lock.unlock() }; entries.append(value) }
}

private final class G64File: @unchecked Sendable {
  let url: URL
  private let lock = NSLock()
  init(_ url: URL) throws { self.url = url; try Data().write(to: url) }
  func read(_ offset: Int64, _ count: Int) throws -> Data {
    lock.lock()
    defer { lock.unlock() }
    guard offset >= 0, count >= 0 else { throw CloudFailure.invalidRequest }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    try handle.seek(toOffset: UInt64(offset))
    return try handle.read(upToCount: min(count, BackendArrivalChatPaths.bufferBytes)) ?? Data()
  }
  func write(_ offset: Int64, _ bytes: Data) throws {
    lock.lock()
    defer { lock.unlock() }
    guard offset >= 0 else { throw CloudFailure.invalidRequest }
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seek(toOffset: UInt64(offset))
    try handle.write(contentsOf: bytes)
    try handle.synchronize()
  }
}

private actor G64Gate {
  private var entered = false
  private var opened = false
  private var entrance: [CheckedContinuation<Void, Never>] = []
  private var pending: [CheckedContinuation<Void, Never>] = []
  func enter() async {
    entered = true
    let waiters = entrance
    entrance.removeAll()
    for waiter in waiters { waiter.resume() }
    if !opened { await withCheckedContinuation { pending.append($0) } }
  }
  func waitUntilEntered() async {
    if !entered { await withCheckedContinuation { entrance.append($0) } }
  }
  func open() {
    opened = true
    let waiters = pending
    pending.removeAll()
    for waiter in waiters { waiter.resume() }
  }
}

/// Synthetic G21 owner: durable bytes are reopened before its real scratch removal. It never
/// supplies production code, a service receipt or a real account/key/provider.
private actor G64Keeper: BackendArrivalRawChatKeeping {
  let root: URL
  let source: URL
  init(root: URL, source: URL) { self.root = root; self.source = source }
  func keep(_ record: BackendArrivalChats.Record, raw: BackendArrivalChats.Raw) throws {
    let bytes = try raw.read(0, Int(record.byteLength))
    guard CloudSyncBytes.hash(bytes) == record.rawSha256 else { throw CloudFailure.checksumMismatch }
    let url = root.appendingPathComponent("retained/" + record.versionId + ".bytes")
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try bytes.write(to: url, options: .atomic)
    guard try Data(contentsOf: url) == bytes else { throw CloudFailure.checksumMismatch }
  }
  func retainedBytes(_ record: BackendArrivalChats.Record) throws -> Data {
    try Data(contentsOf: root.appendingPathComponent("retained/" + record.versionId + ".bytes"))
  }
  func retainOriginal(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) throws {
    let bytes = try Data(contentsOf: root.appendingPathComponent("retained/" + entry.versionId + ".bytes"))
    guard original.rawBytes == entry.rawBytes.value, original.rawSha256 == entry.rawSha256,
      CloudSyncBytes.hash(bytes) == entry.rawSha256 else { throw CloudFailure.checksumMismatch }
  }
  func manualAccess() -> BackendArrivalComposition.ManualAccess { .init(owners: { ["raw-chats": self] }) }
  func arrivalW8Item(_ entry: ArrivalEntry) -> CloudDeleteItem? { nil }
  func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) -> CloudDeleteMark? { nil }
  func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease) throws -> BackendArrivalW8Delete.OwnerAnswer {
    guard case .removeVerified(let entry, _, let generation, let committedAt) = action,
      generation.value == 7, committedAt == 1000 else { throw CloudFailure.invalidRequest }
    try entry.validate()
    guard let removal = entry.removed, removal.by == "ai", removal.scope == "everywhere" else { throw CloudFailure.invalidRequest }
    let record = try CloudWire.decode(BackendArrivalChats.Record.self,
      from: CloudWire.canonical(entry.payload), maximumBytes: CloudArrivalWire.maximumManifestBytes)
    guard try record.entry(removed: removal) == entry else { throw CloudFailure.invalidRequest }
    guard try retainedBytes(record) == Data(contentsOf: source) else { throw CloudFailure.checksumMismatch }
    try lease.require([entry])
    try lease.withMutation { try FileManager.default.removeItem(at: source) }
    return .done
  }
  func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by: CloudDeleteActor) throws -> CloudBinGroup { throw CloudFailure.unavailable }
  func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) throws -> [CloudDeleteItem] { throw CloudFailure.unavailable }
  func notHere() -> [CloudNotHereItem] { [] }
  func binGroups() throws -> [CloudBinGroup] { throw CloudFailure.unavailable }
  func putBackGroup(_ group: String) throws -> [CloudDeleteItem] { throw CloudFailure.unavailable }
  func deleteForGood(_ items: [CloudDeleteItem]) throws { throw CloudFailure.unavailable }
}
