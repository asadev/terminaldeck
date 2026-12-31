import Foundation
import XCTest
@testable import TerminalDeckNativeCore

/// Indexed, memory-only transport: neither setup nor measured transfer touches an account or network.
private actor TransferMemoryTransport: CloudTransportPort, CloudSyncObjectIO {
  let localDevice: String
  var entries: [CloudChangeEntry] = []
  var payloads: [String: Data] = [:]
  var receipts: [String: CloudReceipt] = [:]
  var streams: [AsyncThrowingStream<CloudEvent, Error>.Continuation] = []
  var readCalls = 0, activeDownloads = 0, peakDownloads = 0
  var downloadDelay: Duration = .zero
  var holdCommit = false, commitStarted = false
  var publishBeforeCommitAnswer = false
  var commitWait: CheckedContinuation<Void, Never>?
  var holdUpload = false, uploadStarted = false
  var uploadWait: CheckedContinuation<Void, Never>?
  var blobReferences: [String: CloudBlobRef] = [:]
  init(device: String) { localDevice = device }
  func delayDownloads(_ delay: Duration) { downloadDelay = delay }
  func blockCommit() { holdCommit = true }
  func blockCommitAfterPublishing() { holdCommit = true; publishBeforeCommitAnswer = true }
  func didStartCommit() -> Bool { commitStarted }
  func blockUpload() { holdUpload = true }
  func didStartUpload() -> Bool { uploadStarted }
  func releaseUpload() { holdUpload = false; let wait = uploadWait; uploadWait = nil; wait?.resume() }
  func releaseCommit() { holdCommit = false; let wait = commitWait; commitWait = nil; wait?.resume() }
  func metrics() -> (reads: Int, peak: Int) { (readCalls, peakDownloads) }
  func seed(_ segments: [CloudSegment], device: String) throws {
    for segment in segments { _ = try append(segment, device: device) }
  }
  @discardableResult
  private func append(_ segment: CloudSegment, device: String) throws -> CloudReceipt {
    let d = segment.descriptor
    if let receipt = receipts[d.segmentId] { return receipt }
    let seq = CloudSequence(UInt64(entries.count + 1))
    payloads[d.segmentId] = try CloudSyncBytes.unbase64(segment.ciphertext)
    let receipt = CloudReceipt(segmentId: d.segmentId, seq: seq, headSeq: seq,
      receipt: .init(requestId: d.requestId, sha256: d.sha256, committedAt: CloudSyncBytes.now()))
    receipts[d.segmentId] = receipt
    entries.append(.init(seq: seq, storageClass: d.storageClass, segmentId: d.segmentId, requestId: d.requestId,
      purpose: d.purpose, domains: d.domains, keyEpoch: d.keyEpoch, sha256: d.sha256, bytes: d.bytes,
      opCount: d.opCount, format: d.format, signature: d.signature, deviceId: device, createdAt: CloudSyncBytes.now(),
      getUrl: URL(string: "https://transfer.test/" + d.segmentId)!))
    for stream in streams { stream.yield(.init(v: 1, type: "changed", id: UUID().uuidString, payload: .init(.object([])))) }
    return receipt
  }
  func commit(_ segment: CloudSegment) async throws -> CloudReceipt {
    commitStarted = true
    let published = publishBeforeCommitAnswer ? try append(segment, device: localDevice) : nil
    if holdCommit { await withCheckedContinuation { commitWait = $0 } }
    try Task.checkCancellation()
    if let published { return published }
    return try append(segment, device: localDevice)
  }
  func changes(after: CloudSequence, limit: Int) async throws -> CloudChangePage {
    readCalls += 1
    let offset = min(entries.count, Int(after.rawValue) ?? 0)
    let page = Array(entries[offset..<min(entries.count, offset + limit)])
    return .init(segments: page, headSeq: .init(UInt64(entries.count)), nextAfter: page.last?.seq ?? after,
      hasMore: offset + page.count < entries.count)
  }
  func download(_ url: URL, maximumBytes: Int) async throws -> Data {
    guard url.host == "transfer.test", let bytes = payloads[url.lastPathComponent], bytes.count <= maximumBytes else {
      throw CloudFailure.invalidRequest
    }
    activeDownloads += 1; peakDownloads = max(peakDownloads, activeDownloads)
    defer { activeDownloads -= 1 }
    if downloadDelay > .zero { try await Task.sleep(for: downloadDelay) }
    return bytes
  }
  func events() -> AsyncThrowingStream<CloudEvent, Error> {
    AsyncThrowingStream { stream in
      streams.append(stream)
      stream.yield(.init(v: 1, type: "hello", id: UUID().uuidString, payload: .init(.object([]))))
    }
  }
  func stop() { releaseCommit(); releaseUpload(); for stream in streams { stream.finish() }; streams = [] }
  func capabilities() -> CloudGate { .init(features: []) }
  func devices() -> CloudDeviceList { .init(devices: [], receiverDeviceId: nil) }
  func state() -> CloudRemoteState {
    .init(headSeq: .init(UInt64(entries.count)), checkpoint: nil, devicesVersion: .zero, vaultState: .unset,
      vaultEpoch: 1, vaultVersion: .zero, capabilities: .init(features: []),
      budget: .init(day: "fixture", requestsLeft: 1_000_000, writesLeft: 1_000_000, bytesLeft: 1_000_000_000))
  }
  func applied(brainSeq: CloudSequence, secretsSeq: CloudSequence, checkpointId: String?) -> CloudAppliedReceipt {
    .init(brainSeq: brainSeq, secretsSeq: secretsSeq)
  }
  func checkpoint() -> CloudCheckpoint? { nil }
  func registerDevice(_ request: CloudDeviceRegistration) throws -> CloudDeviceRegistrationReceipt { throw CloudFailure.unsupportedFormat }
  func upload(_ bytes: Data, ticket: CloudBlobTicket) async throws {
    uploadStarted = true
    if holdUpload { await withCheckedContinuation { uploadWait = $0 } }
    try Task.checkCancellation()
    payloads[ticket.blobId] = bytes
  }
  func prepareBlobs(_ items: [CloudBlobUpload]) -> [CloudBlobTicket] {
    items.map { .init(uploadId: $0.uploadId, blobId: $0.blobId, putUrl: URL(string: "https://transfer.test/" + $0.blobId),
      headers: [:], ticket: "fixture-only", expiresAt: CloudSyncBytes.now() + 300_000, alreadyPresent: blobReferences[$0.blobId] != nil) }
  }
  func finalizeBlobs(_ items: [CloudBlobFinalize]) throws -> [CloudBlobResult] {
    try items.map { item in
      guard let bytes = payloads[item.blobId] else { throw CloudFailure.unavailable }
      let reference = CloudSyncBytes.blob(bytes, envelope: try JSONDecoder().decode(CloudContentEnvelope.self, from: bytes))
      blobReferences[item.blobId] = reference
      return .init(uploadId: item.uploadId, blob: reference)
    }
  }
  func readBlobs(ids: [String]) throws -> [CloudBlobDownload] {
    try ids.map { id in
      guard let reference = blobReferences[id] else { throw CloudFailure.unavailable }
      return .init(blob: reference, getUrl: URL(string: "https://transfer.test/" + id)!, expiresAt: CloudSyncBytes.now() + 60_000)
    }
  }
  func publishCheckpoint(_ request: CloudCheckpointRequest) throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
  func verifyCheckpoint(id: String, inventoryDigest: String, counts: CloudCounts) throws -> [String] { throw CloudFailure.unsupportedFormat }
  func takeLease(_ request: CloudLeaseRequest) throws -> CloudLease { throw CloudFailure.unsupportedFormat }
  func releaseLease(resourceId: String, generation: CloudSequence) throws { throw CloudFailure.unsupportedFormat }
}

private actor TransferApplyLog {
  var domains: [String] = []
  func append(_ domain: String) { domains.append(domain) }
  func values() -> [String] { domains }
}
private actor TransferCountingOwner: CloudDomainAdapter {
  nonisolated let inventoryRows = ["I01"]
  let domain: String
  let log: TransferApplyLog
  var ids: [String] = []
  var inventoryCalls = 0
  init(domain: String, log: TransferApplyLog) { self.domain = domain; self.log = log }
  func count() -> Int { ids.count }
  func order() -> [String] { ids }
  func inventories() -> Int { inventoryCalls }
  func resetInventories() { inventoryCalls = 0 }
  func sourceInventory() -> [CloudSourceInventory] {
    inventoryCalls += 1
    return [.init(sourceId: "transfer-" + domain, inventoryRow: "I01", domain: domain,
      items: ids.count, bytes: 0, complete: true, blockedReasons: [])]
  }
  func snapshot(cut: CloudSnapshotCut) -> CloudDomainSnapshot { .init(cut: cut, operations: [], files: [], coverage: []) }
  func changes(after: String?) -> AsyncThrowingStream<CloudOperation, Error> { AsyncThrowingStream { $0.finish() } }
  func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) throws -> CloudPreparedImport {
    try CloudSyncPack.validate(operations)
    return .init(preparationId: UUID().uuidString.lowercased(), operations: operations, files: files)
  }
  func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async -> CloudImportReceipt {
    ids += prepared.operations.map(\.opId)
    await log.append(domain)
    return .init(preparationId: prepared.preparationId, inventoryRow: "I01",
      results: prepared.operations.map { .init(entityId: $0.entityId, status: .applied) },
      counts: .init(domains: 1, records: prepared.operations.count, files: 0, bytes: 0, blocked: 0))
  }
  func verify(_ receipt: CloudImportReceipt) -> CloudVerification { .init(verified: true, counts: receipt.counts, reasons: []) }
}

extension CloudSyncTests {
  private func transferOperation(_ domain: String, index: Int, origin: String) throws -> CloudOperation {
    let base = try op(entity: "\(domain)-\(index)", origin: origin)
    return .init(v: base.v, opId: base.opId, originDevice: origin, domain: domain, entityId: base.entityId,
      revision: base.revision, parents: [], kind: .put, projectId: base.projectId,
      source: .init(sourceId: "transfer-" + domain, recordId: base.opId), createdAt: base.createdAt,
      payload: base.payload, payloadHash: base.payloadHash)
  }
  private func transferEngine(server: TransferMemoryTransport, domains: [String], log: TransferApplyLog) async throws
    -> (CloudSyncEngine, CloudSyncStore, [TransferCountingOwner]) {
    let store = try makeStore(scratch())
    let local = CloudSyncTestIdentity(deviceId: device, seed: 7)
    let peer = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: makeContent(),
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1, brainDomains: Set(domains),
      signer: { try local.sign($0) }, trust: CloudSyncFixtureTrust([local, peer]))
    var owners: [TransferCountingOwner] = []
    for domain in domains {
      let owner = TransferCountingOwner(domain: domain, log: log)
      try await engine.register(adapter: owner); owners.append(owner)
    }
    return (engine, store, owners)
  }

  func testTransferDownloadsOverlapButApplyInFeedOrderAndCoverageRunsOnce() async throws {
    let server = TransferMemoryTransport(device: device), peer = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let (engine, store, owners) = try await transferEngine(server: server, domains: ["memory"], log: TransferApplyLog())
    var operations: [CloudOperation] = [], segments: [CloudSegment] = []
    for index in 0..<24 {
      let operation = try transferOperation("memory", index: index, origin: peer.deviceId)
      operations.append(operation); segments.append(try await signedSegment([operation], by: peer))
    }
    try await server.seed(segments, device: peer.deviceId)
    await server.delayDownloads(.milliseconds(20)); await owners[0].resetInventories()
    _ = try await engine.pull()
    let metrics = await server.metrics(), order = await owners[0].order(), inventories = await owners[0].inventories()
    XCTAssertEqual(order, operations.map(\.opId))
    XCTAssertGreaterThan(metrics.peak, 1)
    XCTAssertLessThanOrEqual(metrics.peak, CloudSyncEngine.parallelEntryDownloads)
    XCTAssertEqual(inventories, 1, "coverage is refreshed after the batch, never per prefetched pack")
    XCTAssertEqual(try store.value("brainSeq") as CloudSequence?, CloudSequence(24))
  }

  func testTransferNewArrivalAppliesWhileOwnCommitIsStillBlocked() async throws {
    let server = TransferMemoryTransport(device: device), peer = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let (engine, _, owners) = try await transferEngine(server: server, domains: ["memory"], log: TransferApplyLog())
    _ = try await engine.enqueue([transferOperation("memory", index: 0, origin: device)])
    await server.blockCommit()
    let sending = Task { try await engine.flush() }
    let deadline = Date().addingTimeInterval(5)
    while !(await server.didStartCommit()), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    let started = await server.didStartCommit()
    XCTAssertTrue(started)
    let incoming = try transferOperation("memory", index: 1, origin: peer.deviceId)
    let incomingSegment = try await signedSegment([incoming], by: peer)
    try await server.seed([incomingSegment], device: peer.deviceId)
    // Starting the event owner sends hello while the immutable outgoing request is blocked.
    await engine.startEvents()
    while await owners[0].count() == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    let arrivedBeforeRelease = await owners[0].order()
    await server.releaseCommit()
    _ = try await sending.value
    await engine.stop()
    XCTAssertEqual(arrivedBeforeRelease, [incoming.opId], "a new arrival must not wait for the upload to return")
  }

  func testTransferForeignEntryBehindPublishedOwnCommitArrivesBeforeItsHTTPAnswer() async throws {
    let server = TransferMemoryTransport(device: device), peer = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let (engine, store, owners) = try await transferEngine(server: server, domains: ["memory"], log: TransferApplyLog())
    let own = try transferOperation("memory", index: 0, origin: device)
    _ = try await engine.enqueue([own])
    await server.blockCommitAfterPublishing()
    let sending = Task { try await engine.flush() }
    let deadline = Date().addingTimeInterval(5)
    while !(await server.didStartCommit()), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    let incoming = try transferOperation("memory", index: 1, origin: peer.deviceId)
    let incomingSegment = try await signedSegment([incoming], by: peer)
    try await server.seed([incomingSegment], device: peer.deviceId)
    await engine.startEvents()
    while await owners[0].count() == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    let beforeACK = await owners[0].order()
    let cursorBeforeACK: CloudSequence? = try store.value("brainSeq")
    let waitingBeforeACK = try store.kindWaitingCount()
    let backlogBeforeACK = try await engine.backlogWaits(after: nil, domain: "memory")
    let readLog = TransferApplyLog()
    let firstRead = Task {
      try await engine.firstRead(owner: "fixture owner", domains: ["memory"])
      await readLog.append("finished")
    }
    let readDeadline = Date().addingTimeInterval(2)
    while await readLog.values().isEmpty, Date() < readDeadline { try await Task.sleep(for: .milliseconds(5)) }
    let readFinishedBeforeACK = !(await readLog.values()).isEmpty
    await server.releaseCommit()
    _ = try await sending.value
    firstRead.cancel()
    _ = try? await firstRead.value
    _ = try await engine.pull()
    let afterACK = await owners[0].order()
    await engine.stop()
    XCTAssertEqual(beforeACK, [incoming.opId], "a published own position must not hold the foreign entry behind it")
    XCTAssertEqual(cursorBeforeACK, CloudSequence(2))
    XCTAssertEqual(waitingBeforeACK, 1, "own pack stays pending until authenticated ACK and byte readback")
    XCTAssertEqual(backlogBeforeACK, false, "an outgoing ACK is not incoming download backlog")
    XCTAssertTrue(readFinishedBeforeACK, "the owner's first read must finish while its own ACK still waits")
    XCTAssertEqual(afterACK, [incoming.opId], "the old own operation must never echo into the adapter")
    XCTAssertEqual(try store.kindWaitingCount(), 0)
    XCTAssertEqual(try store.value("brainSeq") as CloudSequence?, CloudSequence(2))
    XCTAssertEqual(try store.value("headSeq") as CloudSequence?, CloudSequence(2))
  }

  func testTransferRestartKeepsPublishedUnacknowledgedOwnPackPendingWithoutEcho() async throws {
    let server = TransferMemoryTransport(device: device)
    let local = CloudSyncTestIdentity(deviceId: device, seed: 7), peer = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let (engine, store, owners) = try await transferEngine(server: server, domains: ["memory"], log: TransferApplyLog())
    let own = try transferOperation("memory", index: 0, origin: device)
    let ownSegment = try await signedSegment([own], by: local)
    let incoming = try transferOperation("memory", index: 1, origin: peer.deviceId)
    let incomingSegment = try await signedSegment([incoming], by: peer)
    // Durable state left by a process that passed its published own position,
    // then died before the HTTP answer arrived. No in-memory committing ID exists.
    _ = try store.enqueue([own])
    try store.saveSegment(ownSegment, operationIds: [own.opId], deviceId: device)
    try store.set("pending-own-feed:1", ownSegment.descriptor.segmentId)
    try store.waitForKind(seq: .init(1), storageClass: .brain, deviceId: device, domains: ["memory"])
    try store.set("brainSeq", CloudSequence(1))
    try store.set("headSeq", CloudSequence(2))
    try await server.seed([ownSegment], device: device)
    try await server.seed([incomingSegment], device: peer.deviceId)
    _ = try await engine.pull()
    let beforeACK = await owners[0].order()
    let backlogBeforeACK = try await engine.backlogWaits(after: nil, domain: "memory")
    XCTAssertEqual(beforeACK, [incoming.opId])
    XCTAssertEqual(backlogBeforeACK, false)
    XCTAssertEqual(try store.kindWaitingCount(), 1)
    XCTAssertEqual(try store.value("brainSeq") as CloudSequence?, CloudSequence(2))
    _ = try await engine.flush() // idempotent commit obtains the lost ACK and reads its bytes back
    _ = try await engine.pull()
    let afterACK = await owners[0].order()
    await engine.stop()
    XCTAssertEqual(afterACK, [incoming.opId])
    XCTAssertEqual(try store.kindWaitingCount(), 0)
    XCTAssertEqual(try store.value("brainSeq") as CloudSequence?, CloudSequence(2))
    XCTAssertEqual(try store.value("headSeq") as CloudSequence?, CloudSequence(2))
  }

  func testTransferNewArrivalAppliesWhileFileUploadIsStillBlocked() async throws {
    let server = TransferMemoryTransport(device: device), peer = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let (engine, _, owners) = try await transferEngine(server: server, domains: ["memory"], log: TransferApplyLog())
    let (attachment, _) = try await sealedAttachment(root: scratch())
    _ = try await engine.enqueue([referencing(attachment)], files: [attachment])
    await server.blockUpload()
    let sending = Task { try await engine.flush() }
    let deadline = Date().addingTimeInterval(5)
    while !(await server.didStartUpload()), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    let started = await server.didStartUpload()
    XCTAssertTrue(started)
    let incoming = try transferOperation("memory", index: 1, origin: peer.deviceId)
    let segment = try await signedSegment([incoming], by: peer)
    try await server.seed([segment], device: peer.deviceId)
    await engine.startEvents()
    while await owners[0].count() == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
    let arrivedBeforeRelease = await owners[0].order()
    await server.releaseUpload()
    _ = try await sending.value
    await engine.stop()
    XCTAssertEqual(arrivedBeforeRelease, [incoming.opId], "file bytes must not monopolize the engine's arrival owner")
  }

  func testTransferFirstArrivalFindsUsableContextBeforeOlderChats() async throws {
    XCTAssertLessThan(CloudSyncEngine.waitingPriority([CloudBrainFilesFormat.domain("I26")]), CloudSyncEngine.waitingPriority(["agents"]))
    XCTAssertLessThan(CloudSyncEngine.waitingPriority([CloudBrainFilesFormat.domain("I26")]), CloudSyncEngine.waitingPriority(["brain/files/i20"]))
    let server = TransferMemoryTransport(device: device), peer = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let essential = ["projects", "project-folders", "agents", "accounts", "settings", "brain/memory/i05"]
    let log = TransferApplyLog()
    let (engine, store, owners) = try await transferEngine(server: server, domains: essential + ["brain/files/i20"], log: log)
    var segments: [CloudSegment] = []
    for index in 0..<130 {
      segments.append(try await signedSegment([transferOperation("brain/files/i20", index: index, origin: peer.deviceId)], by: peer))
    }
    for (index, domain) in essential.enumerated() {
      segments.append(try await signedSegment([transferOperation(domain, index: index, origin: peer.deviceId)], by: peer))
    }
    try await server.seed(segments, device: peer.deviceId)
    _ = try await engine.pull()
    let first = await log.values(), oldChats = await owners.last!.count()
    XCTAssertEqual(first, essential)
    XCTAssertEqual(oldChats, 0)
    XCTAssertEqual(try store.kindWaitingCount(), 130)
    _ = try await engine.pull()
    let chats = await owners.last!.count()
    XCTAssertEqual(chats, 130)
    XCTAssertEqual(try store.kindWaitingCount(), 0)
  }

  /// The shape of his Mac on 22 Dec (32,000 history packs, 70,000 chats) at a tenth of its size, with a tenth of the packs in
  /// one batch: the same 32 batches. At full size it said how fast the Mac was that day (152 to 301 s of its 300 s, 26 Dec).
  /// What made such a drain slow is counted now, not timed: batches, list reads and page reads.
  func testTransferLiveShapeHistoryPacksAndChatsDrainInBoundedBatches() async throws {
    let historyCount = 3_200, chatCount = 7_000
    let server = TransferMemoryTransport(device: device), peer = CloudSyncTestIdentity(deviceId: secondMac, seed: 8)
    let domains = ["brain/memory/i02", "brain/files/i20", "projects", "project-folders", "agents", "accounts", "settings", "brain/memory/i05"]
    let log = TransferApplyLog()
    let (engine, store, owners) = try await transferEngine(server: server, domains: domains, log: log)
    let perBatch = CloudSyncEngine.kindWaitingPerPullDefault / 10
    await engine.setKindWaitingPerPull(perBatch)
    var segments: [CloudSegment] = []
    for index in 0..<historyCount {
      segments.append(try await signedSegment([transferOperation(domains[0], index: index, origin: peer.deviceId)], by: peer))
    }
    for start in stride(from: 0, to: chatCount, by: 250) {
      let operations = try (start..<min(chatCount, start + 250)).map { try transferOperation(domains[1], index: $0, origin: peer.deviceId) }
      segments.append(try await signedSegment(operations, by: peer))
    }
    for (index, domain) in domains.dropFirst(2).enumerated() {
      segments.append(try await signedSegment([transferOperation(domain, index: index, origin: peer.deviceId)], by: peer))
    }
    try await server.seed(segments, device: peer.deviceId)
    try store.transaction {
      for (index, segment) in segments.enumerated() {
        try store.waitForKind(seq: .init(UInt64(index + 1)), storageClass: .brain, deviceId: peer.deviceId, domains: segment.descriptor.domains)
      }
      try store.set("brainSeq", CloudSequence(UInt64(segments.count)))
      try store.set("headSeq", CloudSequence(UInt64(segments.count)))
      try store.set("baseline", "feed")
    }
    let started = Date(), batches = (segments.count + perBatch - 1) / perBatch
    let listReads = await engine.quietReads.kindWaiting, pageReads = await server.metrics().reads
    var pulls = 0
    repeat { _ = try await engine.pull(); pulls += 1 } while try store.kindWaitingCount() > 0 && pulls < batches
    let seconds = Date().timeIntervalSince(started)
    let history = await owners[0].count(), chats = await owners[1].count(), order = await log.values()
    XCTAssertEqual(history, historyCount)
    XCTAssertEqual(chats, chatCount)
    XCTAssertEqual(Array(order.prefix(6)), Array(domains.dropFirst(2)))
    XCTAssertEqual(try store.kindWaitingCount(), 0, "every batch takes its full share: \(batches) batches for \(segments.count) packs")
    let before = await server.metrics().reads, listsRead = await engine.quietReads.kindWaiting - listReads
    XCTAssertLessThanOrEqual(listsRead, pulls, "the whole waiting list is read once per batch, never per pack")
    // One read of the feed and at most one page anew per batch, and each page of positions once.
    XCTAssertLessThanOrEqual(before - pageReads, 3 * pulls + 2 * (segments.count / CloudSyncEngine.feedPageLimit + 1), "waiting packs are read in pages, never one by one")
    await engine.startEvents()
    // Starting automatic sync also performs its finite startup housekeeping
    // over these 10,200 imported operations. Observe a sustained idle state
    // after hello has arrived, rather than sampling between its startup turns.
    let idleDeadline = Date().addingTimeInterval(30)
    var idleSince: Date?
    var idleReads: Int?
    var reachedIdle = false
    while Date() < idleDeadline {
      let reads = await server.metrics().reads
      let state = await engine.debugSyncInvariant()
      if reads > before, state.idle, state.broken == nil {
        if idleReads != reads { idleReads = reads; idleSince = Date() }
        if let idleSince, Date().timeIntervalSince(idleSince) >= 0.25 { reachedIdle = true; break }
      } else { idleSince = nil; idleReads = nil }
      try await Task.sleep(for: .milliseconds(10))
    }
    let idle = await engine.debugSyncInvariant()
    XCTAssertTrue(idle.idle, "the startup read must finish before the idle interval")
    XCTAssertNil(idle.broken, "an empty backlog must leave no unfinished step")
    XCTAssertTrue(reachedIdle, "startup must reach a sustained quiet state")
    let settled = await server.metrics().reads
    try await Task.sleep(for: .seconds(1))
    let quiet = await server.metrics().reads
    let afterQuiet = await engine.debugSyncInvariant()
    await engine.stop()
    XCTAssertEqual(quiet, settled, "the empty backlog must stop requesting work")
    XCTAssertTrue(afterQuiet.idle, "the empty backlog must remain idle")
    XCTAssertNil(afterQuiet.broken)
    print("transfer live shape: \(historyCount) history packs + \(chatCount) chat operations; \(pulls) batches; \(seconds) s; idle reads \(quiet - settled); startup reads \(settled - before)")
  }
}

/// 26 Dec (s39): the own packs that wait for their acknowledgement were decoded and hashed again at every question.
extension CloudSyncTests {
  /// The answer as it was made before: every pack decoded at every call. The reference of the two tests below.
  private func pendingOwnFeedAsBefore(_ store: CloudSyncStore, decoded: inout Int) throws -> Set<String> {
    var skipped = Set<String>()
    for mark in try store.rows("SELECT key,value FROM metadata WHERE key LIKE 'pending-own-feed:%'") {
      let key = String(decoding: mark[0], as: UTF8.self), seq = String(key.dropFirst("pending-own-feed:".count))
      guard let n = UInt64(seq), n > 0, let id = try? JSONDecoder().decode(String.self, from: mark[1]),
        let row = try store.rows("SELECT bytes,receipt FROM segments WHERE segmentId=? AND EXISTS (SELECT 1 FROM segment_bindings b WHERE b.segmentId=segments.segmentId AND b.deviceId=?)",
          [Data(id.utf8), Data(device.utf8)]).first,
        row[1].isEmpty else {
        try store.execute("DELETE FROM metadata WHERE key=?", [Data(key.utf8)])
        continue
      }
      decoded += 1
      let segment = try JSONDecoder().decode(CloudSegment.self, from: row[0])
      let bytes = try CloudSyncBytes.unbase64(segment.ciphertext)
      guard segment.descriptor.segmentId == id, Int64(bytes.count) == segment.descriptor.bytes,
        CloudSyncBytes.hash(bytes) == segment.descriptor.sha256 else { throw CloudFailure.checksumMismatch }
      if segment.descriptor.storageClass == .brain, try !store.goesUpAgain(id, deviceId: device) {
        try store.execute("DELETE FROM metadata WHERE key=?", [Data(key.utf8)])
        continue
      }
      skipped.insert(seq)
    }
    return skipped
  }
  /// One own pack; `secrets`: the same bytes described as a pack of saved passwords.
  private func ownWaitingPack(_ index: Int, secrets: Bool = false) async throws -> (operation: CloudOperation, segment: CloudSegment) {
    let operation = try transferOperation("memory", index: index, origin: device)
    let made = try await signedSegment([operation], by: CloudSyncTestIdentity(deviceId: device, seed: 7))
    guard secrets else { return (operation, made) }
    let d = made.descriptor
    return (operation, .init(descriptor: .init(segmentId: d.segmentId, requestId: d.requestId, storageClass: .secrets, purpose: .secret,
      domains: d.domains, keyEpoch: d.keyEpoch, sha256: d.sha256, bytes: d.bytes, opCount: d.opCount, format: d.format, signature: d.signature),
      ciphertext: made.ciphertext))
  }

  func testTransferOwnWaitingPackIsDecodedOnceHoweverOftenItIsAsked() async throws {
    let (engine, store, _) = try await transferEngine(server: TransferMemoryTransport(device: device), domains: ["memory"], log: TransferApplyLog())
    let start = await engine.ownWaitingDecoded
    var packs: [(operation: CloudOperation, segment: CloudSegment)] = []
    for index in 0..<5 {
      let pack = try await ownWaitingPack(index, secrets: index == 4)
      _ = try store.enqueue([pack.operation])
      try store.saveSegment(pack.segment, operationIds: [pack.operation.opId], deviceId: device)
      try store.set("pending-own-feed:\(index + 1)", pack.segment.descriptor.segmentId)
      packs.append(pack)
    }
    for _ in 0..<50 {
      let answer = try await engine.pendingOwnFeedSequences()
      XCTAssertEqual(answer, ["1", "2", "3", "4", "5"])
    }
    let once = await engine.ownWaitingDecoded
    XCTAssertEqual(once - start, 5, "one decode per pack")
    // A pack whose bytes do not match throws every time and is never taken as checked.
    let bad = try await ownWaitingPack(5), id = Data(bad.segment.descriptor.segmentId.utf8)
    _ = try store.enqueue([bad.operation])
    try store.saveSegment(bad.segment, operationIds: [bad.operation.opId], deviceId: device)
    try store.set("pending-own-feed:6", bad.segment.descriptor.segmentId)
    let damaged = CloudSegment(descriptor: bad.segment.descriptor, ciphertext: CloudSyncBytes.base64(Data("other bytes".utf8)))
    try store.execute("UPDATE segments SET bytes=? WHERE segmentId=?", [try CloudSyncCanonical.encode(damaged), id])
    for _ in 0..<2 {
      do { _ = try await engine.pendingOwnFeedSequences(); XCTFail("a pack that does not match must throw") }
      catch { XCTAssertEqual(error as? CloudFailure, .checksumMismatch) }
    }
    let afterBad = await engine.ownWaitingDecoded
    XCTAssertEqual(afterBad - once, 2, "asked again, checked again; the others are not")
    try store.execute("UPDATE segments SET bytes=? WHERE segmentId=?", [try CloudSyncCanonical.encode(bad.segment), id])
    let whole = try await engine.pendingOwnFeedSequences()
    XCTAssertEqual(whole.count, 6)
    // The memory goes with the pack: once its mark is gone, a new mark is checked again.
    try store.execute("DELETE FROM metadata WHERE key=?", [Data("pending-own-feed:1".utf8)])
    let fewer = try await engine.pendingOwnFeedSequences()
    XCTAssertEqual(fewer.count, 5)
    let before = await engine.ownWaitingDecoded
    try store.set("pending-own-feed:1", packs[0].segment.descriptor.segmentId)
    _ = try await engine.pendingOwnFeedSequences()
    let again = await engine.ownWaitingDecoded
    XCTAssertEqual(again - before, 1)
    await engine.stop()
  }

  func testTransferOwnWaitingAnswerIsTheSameAsBeforeInEveryState() async throws {
    let (engine, store, _) = try await transferEngine(server: TransferMemoryTransport(device: device), domains: ["memory"], log: TransferApplyLog())
    let twin = try makeStore(scratch()), both = [store, twin]
    var packs: [(operation: CloudOperation, segment: CloudSegment)] = []
    for index in 0..<12 {
      let pack = try await ownWaitingPack(index, secrets: index % 4 == 3)
      for one in both {
        _ = try one.enqueue([pack.operation])
        try one.saveSegment(pack.segment, operationIds: [pack.operation.opId], deviceId: device)
      }
      packs.append(pack)
    }
    // The same numbers at every run.
    var state: UInt64 = 0x2612_2026
    func random(_ bound: Int) -> Int {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return Int((state >> 33) % UInt64(bound))
    }
    var decodedBefore = 0, answered = 0
    let start = await engine.ownWaitingDecoded
    for step in 0..<600 {
      let index = random(packs.count), pack = packs[index], id = Data(pack.segment.descriptor.segmentId.utf8)
      let change = random(20), other = random(3) + 1, bytes = try CloudSyncCanonical.encode(pack.segment)
      for one in both {
        switch change {
        case 0...5, 18, 19: try one.set("pending-own-feed:\(index + 1)", pack.segment.descriptor.segmentId)
        case 6: try one.set("pending-own-feed:\((index + 1) * 100 + other)", pack.segment.descriptor.segmentId)
        case 7: try one.set("pending-own-feed:" + ["0", "word", "900"][other - 1], "no such pack")
        case 8: try one.set("pending-own-feed:\(index + 1)", other) // not a pack's name
        case 9: try one.execute("UPDATE segments SET receipt=? WHERE segmentId=?", [Data("{}".utf8), id])
        case 10, 16: try one.execute("UPDATE segments SET receipt=NULL WHERE segmentId=?", [id])
        case 11: try one.execute("UPDATE segment_bindings SET retired=\(other == 1 ? 1 : 0) WHERE segmentId=?", [id])
        case 12: try one.execute("UPDATE segment_bindings SET deviceId=? WHERE segmentId=?", [Data((other == 1 ? secondMac : device).utf8), id])
        case 13: try one.execute("DELETE FROM segments WHERE segmentId=?", [id])
        case 14, 17: try one.execute("INSERT OR IGNORE INTO segments(segmentId,bytes,operationIds) VALUES (?,?,?)",
          [id, bytes, try CloudSyncCanonical.encode([pack.operation.opId])])
        default: try one.execute("UPDATE outbox SET state=? WHERE opId=?", [Data((other == 1 ? "acknowledged" : "queued").utf8), Data(pack.operation.opId.utf8)])
        }
      }
      let was = try pendingOwnFeedAsBefore(twin, decoded: &decodedBefore)
      let now = try await engine.pendingOwnFeedSequences()
      XCTAssertEqual(now, was, "step \(step), change \(change)")
      let marksNow = try store.prefixed("pending-own-feed:").map(\.0), marksWere = try twin.prefixed("pending-own-feed:").map(\.0)
      XCTAssertEqual(marksNow, marksWere, "step \(step), change \(change)")
      answered += now.count
    }
    let decoded = await engine.ownWaitingDecoded - start
    XCTAssertGreaterThan(answered, 600, "the states must hold waiting packs")
    XCTAssertLessThan(decoded * 4, decodedBefore)
    print("own waiting packs over 600 states: decoded \(decodedBefore) times before, \(decoded) now")
    await engine.stop()
  }
}
