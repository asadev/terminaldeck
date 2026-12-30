import Foundation

/// Successful ciphertext movement, not proof that an original is placed or a catalog is complete.
/// Bundle/part identify immutable sealed bytes; upload attempts and observer tokens do not.
public struct ArrivalTransferSample: Sendable {
  public enum Direction: Sendable { case upload, download }
  public let direction: Direction
  public let bundleId: String
  public let partNumber: Int
  public let bytes: Int64
  public let elapsedNanoseconds: UInt64
  public init(direction: Direction, bundleId: String, partNumber: Int,
    bytes: Int64, elapsedNanoseconds: UInt64) {
    self.direction = direction
    self.bundleId = bundleId
    self.partNumber = partNumber
    self.bytes = bytes
    self.elapsedNanoseconds = elapsedNanoseconds
  }
}

/// Composition passes ONE instance to sender and receiver: the eight slots are device-wide.
/// Lower priorities use at most six slots, leaving two immediately available to first-use data.
public actor ArrivalTransferPump {
  private struct Waiter {
    let id: UUID
    let priority: ArrivalPriority
    let continuation: CheckedContinuation<Void, any Error>
  }
  private var waiters = [Waiter]()
  private var active = 0
  private var lowerActive = 0
  private let capacity: Int
  private let reserved: Int
  /// How many run at once now. On a slow line eight big parts together all outlive their tickets and start again
  /// from zero, so a part cut by its time halves this; a part done within a minute adds one again.
  private var width: Int
  public init() {
    capacity = 8
    reserved = 2
    width = 8
  }
  fileprivate init(objectLimit: Int) {
    capacity = objectLimit
    reserved = 2
    width = objectLimit
  }

  public func withSlot<T: Sendable>(priority: ArrivalPriority,
    operation: @Sendable () async throws -> T) async throws -> T {
    let id = UUID()
    try Task.checkCancellation()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        waiters.append(.init(id: id, priority: priority, continuation: continuation))
        drain()
      }
    } onCancel: { Task { await self.cancel(id) } }
    defer { release(priority) }
    try Task.checkCancellation()
    let startedWidth = width, started = DispatchTime.now().uptimeNanoseconds
    do {
      let result = try await operation()
      if width < capacity, DispatchTime.now().uptimeNanoseconds - started < 60_000_000_000 { width += 1 }
      return result
    } catch {
      // Parts that started together are cut together: they halve it once.
      if width == startedWidth, Self.cutByTime(error) { width = max(1, width / 2) }
      throw error
    }
  }
  private static func cutByTime(_ error: any Error) -> Bool {
    if case ArrivalFailure.remote(_, let detail) = error { return detail.code == "ticket_expired" }
    return (error as? URLError)?.code == .timedOut
  }
  private func cancel(_ id: UUID) {
    guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
    waiters.remove(at: index).continuation.resume(throwing: CancellationError())
  }
  private func release(_ priority: ArrivalPriority) {
    active -= 1
    if priority != .firstUse { lowerActive -= 1 }
    drain()
  }
  private func drain() {
    while active < width {
      let candidates = waiters.indices.filter { waiters[$0].priority == .firstUse || lowerActive < max(1, width - reserved) }
      guard let index = candidates.min(by: { waiters[$0].priority < waiters[$1].priority }) else { return }
      let waiter = waiters.remove(at: index)
      active += 1
      if waiter.priority != .firstUse { lowerActive += 1 }
      waiter.continuation.resume()
    }
  }
}

/// Only upload operations are exposed. There is no download/readback port.
public struct ArrivalSenderTransport: Sendable {
  public var start: @Sendable (ArrivalStartRequest) async throws -> ArrivalStartAnswer
  public var put: @Sendable (String, ArrivalPart, Data, ArrivalTransferTicket) async throws -> ArrivalPartReceipt
  public var initialTicket: @Sendable (ArrivalStartPart) async throws -> ArrivalTransferTicket
  public var status: @Sendable (String, ArrivalCounter?) async throws -> ArrivalStatusAnswer
  public var tickets: @Sendable (String, ArrivalTicketsRequest) async throws -> ArrivalTicketsAnswer
  public var finish: @Sendable (String, ArrivalFinishRequest) async throws -> ArrivalFinishAnswer
  public init(transport: any ArrivalTransportPort) {
    start = { try await transport.start($0) }
    put = { try await transport.put(uploadId: $0, part: $1, ciphertext: $2, ticket: $3) }
    initialTicket = { try await transport.initialTicket($0) }
    status = { try await transport.status(bundleId: $0, cursor: $1) }
    tickets = { try await transport.tickets(bundleId: $0, request: $1) }
    finish = { try await transport.finish(bundleId: $0, request: $1) }
  }
  public init(start: @escaping @Sendable (ArrivalStartRequest) async throws -> ArrivalStartAnswer,
    put: @escaping @Sendable (String, ArrivalPart, Data, ArrivalTransferTicket) async throws -> ArrivalPartReceipt,
    initialTicket: @escaping @Sendable (ArrivalStartPart) async throws -> ArrivalTransferTicket,
    status: @escaping @Sendable (String, ArrivalCounter?) async throws -> ArrivalStatusAnswer,
    tickets: @escaping @Sendable (String, ArrivalTicketsRequest) async throws -> ArrivalTicketsAnswer,
    finish: @escaping @Sendable (String, ArrivalFinishRequest) async throws -> ArrivalFinishAnswer) {
    self.start = start
    self.put = put
    self.initialTicket = initialTicket
    self.status = status
    self.tickets = tickets
    self.finish = finish
  }
}

public protocol ArrivalSenderPort: Sendable {
  func send(descriptor: ArrivalDescriptor, priority: ArrivalPriority) async throws -> ArrivalBundleReceipt
  func resume(bundleId: String) async throws -> ArrivalBundleReceipt
}

/// Inert until send/resume. The journal contains ciphertext and identifiers, never source plaintext or keys.
public actor CloudArrivalSender: ArrivalSenderPort {
  public typealias Sleep = @Sendable (Int64) async throws -> Void
  private let account: String
  private let journal: any ArrivalJournalPort
  private let transport: ArrivalSenderTransport
  private let pump: ArrivalTransferPump
  private let objects = ArrivalTransferPump(objectLimit: 16)
  private let sleep: Sleep
  private let clock: @Sendable () -> Int64
  private let monotonicNanoseconds: @Sendable () -> UInt64
  private var active = Set<String>()
  private var measuredParts: [String: Set<Int>] = [:]
  /// A mailbox acknowledgement is task coordination only, never an upload/placement receipt.
  private final class TransferAcknowledgement: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<Void, Never>?
    func finish() {
      let waiting = lock.withLock {
        finished = true
        let waiting = continuation
        continuation = nil
        return waiting
      }
      waiting?.resume()
    }
    func wait() async {
      await withTaskCancellationHandler(operation: {
        await withCheckedContinuation { continuation in
          let alreadyFinished = lock.withLock {
            if finished { return true }
            self.continuation = continuation
            return false
          }
          if alreadyFinished { continuation.resume() }
        }
      }, onCancel: { self.finish() })
    }
  }
  private struct TransferEvent: Sendable {
    let sample: ArrivalTransferSample
    let acknowledgement: TransferAcknowledgement
  }
  private struct TransferObserver: Sendable {
    let continuation: AsyncStream<TransferEvent>.Continuation
    let task: Task<Void, Never>
  }
  private enum TransferDelivery { @TaskLocal static var token: UUID? }
  private var transferObservers: [UUID: TransferObserver] = [:]
  private var retiringTransferObservers: [UUID: TransferObserver] = [:]
  private var transferAcknowledgements: [UUID: [UUID: TransferAcknowledgement]] = [:]
  public init(account: String, journal: any ArrivalJournalPort, transport: ArrivalSenderTransport,
    pump: ArrivalTransferPump, sleep: @escaping Sleep = { try await Task.sleep(for: .milliseconds($0)) },
    clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) throws {
    try CloudArrivalWire.uuid(account)
    self.account = account
    self.journal = journal
    self.transport = transport
    self.pump = pump
    self.sleep = sleep
    self.clock = clock
    self.monotonicNanoseconds = { DispatchTime.now().uptimeNanoseconds }
  }

  /// The wall clock still governs ticket expiry. Only the monotonic clock measures a PUT.
  public init(account: String, journal: any ArrivalJournalPort, transport: ArrivalSenderTransport,
    pump: ArrivalTransferPump, sleep: @escaping Sleep = { try await Task.sleep(for: .milliseconds($0)) },
    clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
    monotonicNanoseconds: @escaping @Sendable () -> UInt64) throws {
    try CloudArrivalWire.uuid(account)
    self.account = account
    self.journal = journal
    self.transport = transport
    self.pump = pump
    self.sleep = sleep
    self.clock = clock
    self.monotonicNanoseconds = monotonicNanoseconds
  }

  deinit {
    for pending in transferAcknowledgements.values {
      for acknowledgement in pending.values { acknowledgement.finish() }
    }
    for observer in transferObservers.values {
      observer.continuation.finish()
      observer.task.cancel()
    }
    for observer in retiringTransferObservers.values {
      observer.continuation.finish()
      observer.task.cancel()
    }
  }

  /// A serial, live-only handoff per subscription. Backpressure applies after the PUT slot
  /// releases, so retained events are bounded by the existing active object/part tasks.
  public func arrivalObserveTransfers(_ receive: @escaping @Sendable (ArrivalTransferSample) async -> Void) async -> UUID {
    let token = UUID()
    let (stream, continuation) = AsyncStream<TransferEvent>.makeStream()
    let task = Task {
      await TransferDelivery.$token.withValue(token) {
        for await event in stream {
          guard !Task.isCancelled else { break }
          await receive(event.sample)
          event.acknowledgement.finish()
        }
      }
    }
    transferObservers[token] = .init(continuation: continuation, task: task)
    return token
  }

  /// Returns after this callback has drained. Self-removal cancels queued callbacks and
  /// lets the current callback unwind; a concurrent external removal still awaits that unwind.
  public func arrivalRemoveTransferObserver(_ token: UUID) async {
    guard let observer = transferObservers.removeValue(forKey: token) ?? retiringTransferObservers[token] else { return }
    retiringTransferObservers[token] = observer
    observer.continuation.finish()
    observer.task.cancel()
    if let pending = transferAcknowledgements.removeValue(forKey: token) {
      for acknowledgement in pending.values { acknowledgement.finish() }
    }
    if TransferDelivery.token == token {
      Task { [weak self] in
        await observer.task.value
        await self?.finishedTransferObserver(token)
      }
      return
    }
    await observer.task.value
    finishedTransferObserver(token)
  }

  private func finishedTransferObserver(_ token: UUID) {
    retiringTransferObservers[token] = nil
  }

  private func rememberAcknowledged(_ record: ArrivalJournalRecord) {
    measuredParts[record.bundleId, default: []].formUnion(record.parts.compactMap { $0.receipt == nil ? nil : $0.n })
  }

  private func transferred(_ record: ArrivalJournalRecord, part: ArrivalPart, started: UInt64, ended: UInt64) async throws {
    try Task.checkCancellation()
    // A retry after upload expiry must send the bytes again, but it is still the same
    // logical slice. Recovered receipts seed this set without inventing a time sample.
    guard measuredParts[record.bundleId, default: []].insert(part.n).inserted else { return }
    guard part.bytes.value > 0, ended > started else { return }
    let sample = ArrivalTransferSample(direction: .upload, bundleId: record.bundleId, partNumber: part.n,
      bytes: part.bytes.value, elapsedNanoseconds: ended - started)
    let delivery = UUID()
    var waiting: [(UUID, TransferAcknowledgement)] = []
    for (token, observer) in transferObservers {
      let acknowledgement = TransferAcknowledgement()
      transferAcknowledgements[token, default: [:]][delivery] = acknowledgement
      observer.continuation.yield(.init(sample: sample, acknowledgement: acknowledgement))
      waiting.append((token, acknowledgement))
    }
    await withTaskGroup(of: Void.self) { group in
      for (_, acknowledgement) in waiting { group.addTask { await acknowledgement.wait() } }
    }
    for (token, _) in waiting {
      transferAcknowledgements[token]?[delivery] = nil
      if transferAcknowledgements[token]?.isEmpty == true { transferAcknowledgements[token] = nil }
    }
    try Task.checkCancellation()
  }

  public func send(descriptor: ArrivalDescriptor, priority: ArrivalPriority) async throws -> ArrivalBundleReceipt {
    _ = try await journal.save(account: account, descriptor: descriptor, priority: priority)
    return try await resume(bundleId: descriptor.bundleId)
  }

  public func resume(bundleId: String) async throws -> ArrivalBundleReceipt {
    guard active.insert(bundleId).inserted else { throw ArrivalFailure.transferLimit }
    defer { active.remove(bundleId) }
    let record = try await journal.record(bundleId: bundleId, account: account)
    rememberAcknowledged(record)
    if let receipt = record.receipt {
      try await journal.retire(bundleId: bundleId, account: account)
      measuredParts[bundleId] = nil
      return receipt
    }
    return try await objects.withSlot(priority: record.priority) { try await self.run(bundleId: bundleId) }
  }

  private func run(bundleId: String) async throws -> ArrivalBundleReceipt {
    var failures = 0
    while true {
      try Task.checkCancellation()
      do { return try await attempt(bundleId: bundleId) }
      catch {
        if error is CancellationError { throw error }
        if case ArrivalFailure.remote(let status, let detail) = error,
          status == 410, detail.code == "upload_expired" {
          // Only this object is requeued, keeping its descriptor, nonce and exact sealed bytes.
          var record = try await journal.record(bundleId: bundleId, account: account)
          record.uploadId = nil
          record.startRequestId = freshId()
          record.finishRequestId = freshId()
          record.parts = record.parts.map { .init(n: $0.n, cipherHash: $0.cipherHash, localSealedPath: $0.localSealedPath, receipt: nil) }
          record.state = "queued"
          try await journal.update(record)
        } else if !retryable(error) { throw error }
        guard failures < 5 else { throw error }
        let delay: Int64
        if case ArrivalFailure.remote(_, let detail) = error, let retry = detail.retryAfterMs {
          delay = max(1_000, retry)
        } else { delay = Int64(1_000 << failures) }
        failures += 1
        try await sleep(delay)
      }
    }
  }

  private func attempt(bundleId: String) async throws -> ArrivalBundleReceipt {
    var record = try await journal.record(bundleId: bundleId, account: account)
    var initial = [Int: ArrivalTransferTicket]()
    if record.uploadId != nil {
      record = try await recoverStatus(record)
      if let receipt = record.receipt { return receipt }
    } else {
      let response = try await start(record)
      guard response.bundleId == bundleId, response.descriptorHash == record.descriptorHash else { throw ArrivalFailure.checksumMismatch }
      try CloudArrivalWire.uuid(response.uploadId)
      record.uploadId = response.uploadId
      record.state = "open"
      try await journal.update(record)
      for part in response.parts {
        guard initial[part.n] == nil, record.descriptor.parts.contains(where: { $0.n == part.n }) else { throw ArrivalFailure.invalidWire }
        initial[part.n] = try await transport.initialTicket(part)
      }
    }
    guard let uploadId = record.uploadId else { throw ArrivalFailure.invalidWire }
    let pending = record.descriptor.parts.filter { part in record.parts.contains { $0.n == part.n && $0.receipt == nil } }
    // At most eight child tasks exist, even for a 10,000-part archive.
    let snapshot = record
    try await withThrowingTaskGroup(of: Void.self) { group in
      var next = 0
      func add(_ part: ArrivalPart) {
        let ticket = initial[part.n]
        group.addTask { try await self.transfer(snapshot, uploadId: uploadId, part: part, initial: ticket) }
      }
      while next < min(8, pending.count) {
        add(pending[next])
        next += 1
      }
      while try await group.next() != nil {
        if next < pending.count {
          add(pending[next])
          next += 1
        }
      }
    }
    record = try await journal.record(bundleId: bundleId, account: account)
    guard record.parts.allSatisfy({ $0.receipt != nil }) else { throw ArrivalFailure.unavailable }
    record.state = "finishing"
    try await journal.update(record)
    let response = try await transport.finish(bundleId, .init(requestId: record.finishRequestId,
      descriptorHash: record.descriptorHash, partsRoot: CloudArrivalWire.partsRoot(record.descriptor)))
    let receipt = ArrivalBundleReceipt(bundleId: response.bundleId, descriptorHash: response.descriptorHash,
      cipherBytes: response.cipherBytes, partsRoot: response.partsRoot, committedAt: response.committedAt, sequence: response.sequence)
    return try await commit(receipt, record: record)
  }

  private func start(_ original: ArrivalJournalRecord) async throws -> ArrivalStartAnswer {
    let record = try await journal.beginAttempt(bundleId: original.bundleId, account: account)
    return try await transport.start(.init(requestId: record.startRequestId, descriptor: record.descriptor))
  }

  private func transfer(_ record: ArrivalJournalRecord, uploadId: String, part: ArrivalPart,
    initial: ArrivalTransferTicket?) async throws {
    let (started, ended) = try await pump.withSlot(priority: record.priority) {
      let ticket: ArrivalTransferTicket
      if let initial, initial.expiresAt > self.clock() { ticket = initial }
      else {
        let answer = try await self.transport.tickets(record.bundleId, .init(requestId: self.freshId(),
          direction: "upload", partNumbers: [part.n], descriptorHash: record.descriptorHash))
        guard answer.tickets.count == 1, let value = answer.tickets.first,
          value.n == part.n, value.method == "PUT" else { throw ArrivalFailure.invalidWire }
        ticket = value
      }
      guard ticket.n == part.n, ticket.method == "PUT" else {
        throw ArrivalFailure.invalidWire
      }
      let bytes = try await self.journal.read(bundleId: record.bundleId, part: part)
      try Task.checkCancellation()
      let started = self.monotonicNanoseconds()
      let receipt = try await self.transport.put(uploadId, part, bytes, ticket)
      let ended = self.monotonicNanoseconds()
      try Task.checkCancellation()
      guard receipt.uploadId == uploadId, receipt.partNumber == part.n, receipt.bytes == part.bytes,
        receipt.sha256 == part.sha256 else { throw ArrivalFailure.checksumMismatch }
      try await self.journal.accept(bundleId: record.bundleId, account: self.account, uploadId: uploadId,
        receipt: .init(n: receipt.partNumber, bytes: receipt.bytes, sha256: receipt.sha256, etag: receipt.etag, storedAt: receipt.storedAt))
      return (started, ended)
    }
    try await transferred(record, part: part, started: started, ended: ended)
  }

  private func recoverStatus(_ original: ArrivalJournalRecord) async throws -> ArrivalJournalRecord {
    var cursor: ArrivalCounter?
    var seen = Set<String>()
    var uploadId: String?
    var received = Set<Int>()
    repeat {
      let response = try await transport.status(original.bundleId, cursor)
      guard response.bundleId == original.bundleId, response.descriptorHash == original.descriptorHash,
        ["open", "completing", "committed"].contains(response.state),
        uploadId == nil || uploadId == response.uploadId else { throw ArrivalFailure.checksumMismatch }
      uploadId = response.uploadId
      var record = try await journal.record(bundleId: original.bundleId, account: account)
      if record.uploadId != response.uploadId {
        // Status is authoritative about the current attempt after an expiry/restart.
        record.uploadId = response.uploadId
        record.parts = record.parts.map { .init(n: $0.n, cipherHash: $0.cipherHash, localSealedPath: $0.localSealedPath, receipt: nil) }
        try await journal.update(record)
      }
      if response.state == "committed" {
        guard let receipt = response.receipt else { throw ArrivalFailure.invalidWire }
        _ = try await commit(receipt, record: record)
        return try await journal.record(bundleId: original.bundleId, account: account)
      }
      for part in response.parts {
        guard received.insert(part.n).inserted else { throw ArrivalFailure.invalidWire }
        try await journal.accept(bundleId: original.bundleId, account: account, uploadId: response.uploadId, receipt: part)
        measuredParts[original.bundleId, default: []].insert(part.n)
      }
      if let next = response.nextCursor {
        guard seen.insert(next).inserted else { throw ArrivalFailure.invalidWire }
        cursor = try ArrivalCounter(decimal: next)
      } else { cursor = nil }
    } while cursor != nil
    return try await journal.record(bundleId: original.bundleId, account: account)
  }

  private func commit(_ receipt: ArrivalBundleReceipt, record original: ArrivalJournalRecord) async throws -> ArrivalBundleReceipt {
    guard receipt.bundleId == original.bundleId, receipt.descriptorHash == original.descriptorHash,
      receipt.cipherBytes == original.descriptor.cipherBytes,
      receipt.partsRoot == (try CloudArrivalWire.partsRoot(original.descriptor)), receipt.committedAt >= 0 else {
      throw ArrivalFailure.checksumMismatch
    }
    var record = original
    record.state = "committed"
    record.receipt = receipt
    try await journal.update(record)
    try await journal.retire(bundleId: record.bundleId, account: account)
    measuredParts[record.bundleId] = nil
    return receipt
  }
  private func retryable(_ error: any Error) -> Bool {
    if case ArrivalFailure.remote(let status, let detail) = error {
      // A ticket expiry needs fresh tickets, not a new multipart upload or resealing.
      if status == 410 && detail.code == "ticket_expired" { return true }
      return detail.retryable && (status == 429 || status >= 500)
    }
    if let url = error as? URLError { return url.code != .cancelled }
    return false
  }
  private nonisolated func freshId() -> String { UUID().uuidString.lowercased() }
}

public struct ArrivalSourceChange: Hashable, Sendable {
  public let projectId: String?
  public let kind: String
  public init(projectId: String?, kind: String) {
    self.projectId = projectId
    self.kind = kind
  }
}

/// A one-shot event window, never a filesystem scan or outside-service poll.
public actor ArrivalEventCoalescer {
  private let sleep: CloudArrivalSender.Sleep
  private let deliver: @Sendable (Set<ArrivalSourceChange>) async -> Void
  private var pending = Set<ArrivalSourceChange>()
  private var task: Task<Void, Never>?
  private var window: UUID?
  public init(sleep: @escaping CloudArrivalSender.Sleep = { try await Task.sleep(for: .milliseconds($0)) },
    deliver: @escaping @Sendable (Set<ArrivalSourceChange>) async -> Void) {
    self.sleep = sleep
    self.deliver = deliver
  }
  deinit { task?.cancel() }
  public func changed(_ event: ArrivalSourceChange) {
    pending.insert(event)
    guard task == nil else { return }
    let sleep = sleep
    let token = UUID()
    window = token
    task = Task { [weak self] in
      do {
        try await sleep(10_000)
        await self?.flush(token)
      }
      catch { await self?.cancelWindow(token) }
    }
  }
  public func cancel() {
    task?.cancel()
    task = nil
    window = nil
    pending.removeAll()
  }
  private func cancelWindow(_ token: UUID) {
    guard window == token else { return }
    cancel()
  }
  private func flush(_ token: UUID) async {
    guard window == token else { return }
    window = nil
    let events = pending
    pending.removeAll()
    task = nil
    await deliver(events)
  }
}

extension CloudArrivalSender {
  /// The exact optional membership, leaf and delete authority fields survive signing and CAS publication.
  /// The caller supplies the captured action; counts or a scan never manufacture delete authority.
  public nonisolated static func publishIndex(_ draft: ArrivalPublishIndexRequest, subject: String,
    signer: CloudSyncSigner, publish: @Sendable (ArrivalPublishIndexRequest) async throws -> ArrivalIndexPublished) async throws -> ArrivalIndexPublished {
    try draft.inventory.validate()
    try draft.deleteIntent?.validate()
    let signature = try await signer(CloudArrivalWire.indexSignatureMessage(subject: subject, request: draft))
    let request = ArrivalPublishIndexRequest(requestId: draft.requestId, scope: draft.scope, projectId: draft.projectId,
      parentGeneration: draft.parentGeneration, descriptorHash: draft.descriptorHash, indexBundleIds: draft.indexBundleIds,
      inventory: draft.inventory, signature: signature, members: draft.members, deleteIntent: draft.deleteIntent)
    return try await publish(request)
  }
}
