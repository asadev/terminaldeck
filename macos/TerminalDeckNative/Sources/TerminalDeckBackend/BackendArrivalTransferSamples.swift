import Foundation
import TerminalDeckNativeCore

/// A transient projection of receiver-issued evidence. The signed W7 journal is the
/// only progress store; neither transfer bytes nor a captured list author a disk root.
struct BackendArrivalTransferEvidence: Sendable {
  struct Partition: Hashable, Sendable {
    let kind: String
    let projectId: String?
    init(_ kind: String, _ projectId: String?) { self.kind = kind; self.projectId = projectId }
  }
  struct Part: Sendable {
    let partition: Partition
    let bytes: Int64
  }
  let generation: ArrivalCounter
  let root: String
  let rows: [ArrivalProgressRow]
  let parts: [ArrivalPartIdentity: Part]

  static func add(_ left: Int64, _ right: Int64) throws -> Int64 {
    let sum = left.addingReportingOverflow(right)
    guard !sum.overflow, sum.partialValue >= 0 else { throw ArrivalFailure.invalidLayout }
    return sum.partialValue
  }

  /// Called only with the receiver's authenticated full index or ordinary class cut.
  /// When nested raw originals cannot be apportioned from outer envelopes, preserve
  /// the signed denominator and acknowledge the partition only as a whole.
  static func physicalRows(inventory: ArrivalInventory, entries: [ArrivalEntry], result: ArrivalReceiveResult?,
    unavailable: Set<Partition> = []) throws -> [ArrivalProgressRow] {
    try inventory.validate()
    guard inventory.complete else { throw ArrivalReceiveFailure.incompleteScan }
    let partitions = inventory.leaves ?? inventory.kinds.map {
      ArrivalInventoryPartition(kind: $0.kind, projectId: nil, items: $0.items, bytes: $0.bytes, root: $0.root)
    }
    let active = entries.filter { $0.removed == nil }
    let groups = Dictionary(grouping: active) { Partition($0.kind, inventory.leaves == nil ? nil : $0.projectId) }
    let targets = Set(partitions.map { Partition($0.kind, $0.projectId) })
    guard Set(groups.keys).isSubset(of: targets), unavailable.isSubset(of: targets) else { throw ArrivalReceiveFailure.invalidIndex }
    struct Original: Hashable { let record: String; let version: String }
    let originals = Dictionary(grouping: entries) { Original(record: $0.recordId, version: $0.versionId) }
    guard originals.values.allSatisfy({ $0.count == 1 }) else { throw ArrivalReceiveFailure.invalidIndex }
    var placed = Set<Original>(), absent: [Original: ArrivalLocalDisposition] = [:]
    if let result {
      for receipt in result.receipts {
        let id = Original(record: receipt.recordId, version: receipt.versionId)
        guard let entry = originals[id]?.first, receipt.rawSha256 == entry.rawSha256,
          receipt.normalizedSha256 == entry.normalizedSha256, placed.insert(id).inserted else {
          throw ArrivalReceiveFailure.ownerVerification
        }
      }
      for absence in result.intentionalAbsences {
        let id = Original(record: absence.entry.recordId, version: absence.entry.versionId)
        guard originals[id]?.first == absence.entry, !placed.contains(id), absent[id] == nil,
          [.notOnThisDevice, .syncOff].contains(absence.reason) else { throw ArrivalFailure.invalidLayout }
        absent[id] = absence.reason
      }
      guard result.retained.allSatisfy({ item in entries.contains(where: { $0.recordId == item.recordId }) }) else {
        throw ArrivalReceiveFailure.ownerVerification
      }
      guard result.retained.allSatisfy({ item in
        !placed.contains(where: { $0.record == item.recordId }) && !absent.keys.contains(where: { $0.record == item.recordId })
      }) else { throw ArrivalReceiveFailure.ownerVerification }
      for entry in active where placed.contains(Original(record: entry.recordId, version: entry.versionId)) {
        guard entry.slices.allSatisfy({ !result.retryParts.contains(.init(bundleId: $0.bundleId, partNumber: $0.partNumber)) }) else {
          throw ArrivalReceiveFailure.ownerVerification
        }
      }
    }
    return try partitions.map { partition in
      let key = Partition(partition.kind, partition.projectId)
      let members = groups[key] ?? []
      if unavailable.contains(key) { return waiting(partition, reason: "keys") }
      guard !members.isEmpty || partition.items == .zero && partition.bytes == .zero else {
        throw ArrivalReceiveFailure.invalidIndex
      }
      guard let result else { return waiting(partition, reason: "checking") }
      let blocked = result.retained.filter { item in members.contains(where: { $0.recordId == item.recordId }) }
      let reasons = Set(members.compactMap { absent[Original(record: $0.recordId, version: $0.versionId)]?.rawValue })
      guard reasons.count <= 1 else { throw ArrivalFailure.invalidLayout }
      let proof = try ArrivalWholeSetProof.records(members)
      let flat = proof.count == partition.items.value && proof.bytes == partition.bytes.value && proof.root == partition.root
      var arrivedItems: Int64 = 0, arrivedBytes: Int64 = 0, absentItems: Int64 = 0, absentBytes: Int64 = 0
      let complete = blocked.isEmpty && members.allSatisfy {
        let id = Original(record: $0.recordId, version: $0.versionId)
        return placed.contains(id) || absent[id] != nil
      }
      if flat {
        for member in members {
          let id = Original(record: member.recordId, version: member.versionId)
          if placed.contains(id) {
            arrivedItems = try add(arrivedItems, 1); arrivedBytes = try add(arrivedBytes, member.rawBytes.value)
          } else if absent[id] != nil {
            absentItems = try add(absentItems, 1); absentBytes = try add(absentBytes, member.rawBytes.value)
          }
        }
      } else if complete {
        // A nested owner receipt verifies all of its original material. A mixture
        // of physical and absent nested envelopes needs G76's disjoint evidence;
        // outer envelope lengths are never used as a substitute for those bytes.
        guard reasons.isEmpty || members.allSatisfy({ absent[Original(record: $0.recordId, version: $0.versionId)] != nil }) else {
          throw ArrivalReceiveFailure.ownerVerification
        }
        if reasons.isEmpty { arrivedItems = partition.items.value; arrivedBytes = partition.bytes.value }
        else { absentItems = partition.items.value; absentBytes = partition.bytes.value }
      } else if !reasons.isEmpty { throw ArrivalReceiveFailure.ownerVerification }
      let waitingItems = partition.items.value - arrivedItems - absentItems
      let waitingBytes = partition.bytes.value - arrivedBytes - absentBytes
      guard waitingItems >= 0, waitingBytes >= 0 else { throw ArrivalFailure.invalidLayout }
      let satisfied = complete && waitingItems == 0 && waitingBytes == 0
      let absence = try reasons.first.map { reason in
        try ArrivalLocalAbsence(items: .init(absentItems), bytes: .init(absentBytes), reason: reason, verified: satisfied)
      }
      let reason = blocked.contains { $0.reason == "disk_space" } ? "space"
        : blocked.contains { $0.reason == "unsupported" } ? "unsupported" : "checking"
      return try .init(kind: partition.kind, projectId: partition.projectId, targetRoot: partition.root,
        verifiedRoot: satisfied && absence == nil ? partition.root : nil,
        arrivedItems: .init(arrivedItems), arrivedBytes: .init(arrivedBytes), arrivingItems: .zero, arrivingBytes: .zero,
        waitingItems: .init(waitingItems), waitingBytes: .init(waitingBytes), transferBytesDone: .zero, transferBytesTotal: .zero,
        reason: absence?.reason ?? (satisfied ? nil : reason),
        neededBytes: blocked.compactMap(\.neededBytes).max().map { try .init($0) }, localAbsence: absence)
    }
  }

  private static func waiting(_ partition: ArrivalInventoryPartition, reason: String) -> ArrivalProgressRow {
    .init(kind: partition.kind, projectId: partition.projectId, targetRoot: partition.root, verifiedRoot: nil,
      arrivedItems: .zero, arrivedBytes: .zero, arrivingItems: .zero, arrivingBytes: .zero,
      waitingItems: partition.items, waitingBytes: partition.bytes, transferBytesDone: .zero, transferBytesTotal: .zero, reason: reason)
  }

  func rows(direction: String, transferred: [ArrivalPartIdentity: Int64]) throws -> [ArrivalProgressRow] {
    var totals: [Partition: Int64] = [:], done: [Partition: Int64] = [:]
    var accountTransferBytes: Int64 = 0
    for (id, part) in parts {
      accountTransferBytes = try Self.add(accountTransferBytes, part.bytes)
      totals[part.partition] = try Self.add(totals[part.partition] ?? 0, part.bytes)
      if let bytes = transferred[id] {
        guard bytes == part.bytes else { throw ArrivalFailure.checksumMismatch }
        done[part.partition] = try Self.add(done[part.partition] ?? 0, bytes)
      }
    }
    return try rows.map { row in
      let partition = Partition(row.kind, row.projectId)
      let upload = direction == "upload"
      let items = try Self.add(Self.add(row.arrivedItems.value, row.arrivingItems.value),
        Self.add(row.waitingItems.value, row.localAbsence?.items.value ?? 0))
      let bytes = try Self.add(Self.add(row.arrivedBytes.value, row.arrivingBytes.value),
        Self.add(row.waitingBytes.value, row.localAbsence?.bytes.value ?? 0))
      // A placed/recovered or intentionally absent required set needs no further
      // transfer, including parts accepted before this observation subscribed.
      let satisfied = !upload && (row.verifiedRoot != nil || row.localAbsence?.verified == true)
      let transferTotal = satisfied ? 0 : totals[partition] ?? 0
      let transferDone = satisfied ? 0 : done[partition] ?? 0
      let progressing = transferDone > 0 && row.reason != "keys" && row.localAbsence == nil
      let waitingItems = upload ? items : row.waitingItems.value
      let waitingBytes = upload ? bytes : row.waitingBytes.value
      let arrivingItems = progressing ? waitingItems : 0
      let arrivingBytes = progressing ? waitingBytes : 0
      return try .init(kind: row.kind, projectId: row.projectId, targetRoot: row.targetRoot,
        verifiedRoot: upload ? nil : row.verifiedRoot,
        arrivedItems: upload ? .zero : row.arrivedItems, arrivedBytes: upload ? .zero : row.arrivedBytes,
        arrivingItems: .init(arrivingItems), arrivingBytes: .init(arrivingBytes),
        waitingItems: .init(waitingItems - arrivingItems), waitingBytes: .init(waitingBytes - arrivingBytes),
        transferBytesDone: .init(transferDone), transferBytesTotal: .init(transferTotal),
        reason: upload ? (progressing ? nil : "checking") : row.reason,
        neededBytes: upload ? nil : row.neededBytes, localAbsence: upload ? nil : row.localAbsence)
    }
  }
}

public actor BackendArrivalTransferSamples {
  private struct Identity: Hashable {
    let upload: Bool
    let part: ArrivalPartIdentity
  }
  private let reporter: BackendArrivalW7Progress
  private let lifetime: CloudArrivalWriteLifetime
  private var evidence: BackendArrivalTransferEvidence?
  private var samples: [Identity: ArrivalTransferSample] = [:]
  private var pending = Set<Identity>()
  private var observedAt: [Identity: Int64] = [:]
  private var preparations: [UUID: Task<BackendArrivalTransferEvidence, Error>] = [:]
  private var needsPhysical = false
  private var worker: Task<Void, Never>?
  private var failure: (any Error)?
  private var stopped = false

  public init(reporter: BackendArrivalW7Progress, lifetime: CloudArrivalWriteLifetime) {
    self.reporter = reporter; self.lifetime = lifetime
  }

  public func record(_ sample: ArrivalTransferSample) async {
    guard !stopped, lifetime.isActive, !Task.isCancelled else { return }
    do {
      try CloudArrivalWire.uuid(sample.bundleId)
      guard (1...CloudArrivalWire.maximumParts).contains(sample.partNumber), sample.bytes > 0,
        sample.elapsedNanoseconds > 0 else { return }
      let id = Identity(upload: Self.upload(sample), part: .init(bundleId: sample.bundleId, partNumber: sample.partNumber))
      if let previous = samples[id] {
        guard previous.bytes == sample.bytes else { throw ArrivalFailure.checksumMismatch }
        return
      }
      let time = try await reporter.transferTime()
      try check()
      if let previous = samples[id] {
        guard previous.bytes == sample.bytes else { throw ArrivalFailure.checksumMismatch }
        return
      }
      samples[id] = sample
      observedAt[id] = time
      pending.insert(id)
      startWorker()
    } catch { failure = error }
  }

  public func report(generation: ArrivalCounter, index: ArrivalVerifiedIndex, result: ArrivalReceiveResult?) async throws {
    try check()
    let reporter = reporter
    let next = try await prepare { try await reporter.transferEvidence(generation: generation, index: index, result: result) }
    try await install(next, preservePhysical: result == nil)
  }

  /// Additive G71 handoff for the common class-separated receiver. It retains every
  /// signed protected denominator even while only ordinary originals can be opened.
  public func report(generation: ArrivalCounter, cut: ArrivalCatalogClassCut, result: ArrivalReceiveResult?) async throws {
    try check()
    let reporter = reporter
    let next = try await prepare { try await reporter.transferEvidence(generation: generation, cut: cut, result: result) }
    try await install(next, preservePhysical: result == nil)
  }

  private func prepare(_ operation: @escaping @Sendable () async throws -> BackendArrivalTransferEvidence) async throws -> BackendArrivalTransferEvidence {
    try check()
    let id = UUID(), task = Task { try await operation() }
    preparations[id] = task
    defer { preparations[id] = nil }
    let result = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    try check()
    return result
  }

  private func install(_ next: BackendArrivalTransferEvidence, preservePhysical: Bool) async throws {
    try check()
    var next = next
    if let current = evidence {
      guard next.generation >= current.generation,
        next.generation != current.generation || next.root == current.root else { throw ArrivalFailure.identityMismatch }
      if preservePhysical, next.generation == current.generation {
        next = .init(generation: next.generation, root: next.root, rows: current.rows, parts: next.parts)
      }
    }
    evidence = next
    if !preservePhysical || (next.rows.contains(where: { $0.arrivedItems.value + $0.arrivingItems.value + $0.waitingItems.value > 0 }) && !pending.contains(where: { next.parts[$0.part] != nil })) { needsPhysical = true }
    startWorker()
    let running = worker
    await withTaskCancellationHandler(operation: { await running?.value }, onCancel: { running?.cancel() })
    try check()
    if let failure { self.failure = nil; throw failure }
  }

  private func check() throws {
    try Task.checkCancellation()
    guard !stopped else { throw CancellationError() }
    try lifetime.check()
  }

  private static func upload(_ sample: ArrivalTransferSample) -> Bool {
    switch sample.direction { case .upload: true; case .download: false }
  }

  private func transferred(upload: Bool) -> [ArrivalPartIdentity: Int64] {
    Dictionary(uniqueKeysWithValues: samples.filter { $0.key.upload == upload }.map { ($0.key.part, $0.value.bytes) })
  }

  private func startWorker() {
    guard !stopped, evidence != nil, worker == nil, !pending.isEmpty || needsPhysical else { return }
    worker = Task { await self.drain() }
  }

  private func drain() async {
    defer { worker = nil }
    do {
      while let evidence {
        try check()
        // Pre-publication upload samples wait for their signed current membership.
        // They cannot be attached to whichever older generation happened to be open.
        let eligible = pending.filter { evidence.parts[$0.part] != nil }
        guard let first = eligible.sorted(by: {
          ($0.upload ? 0 : 1, $0.part.bundleId, $0.part.partNumber) < ($1.upload ? 0 : 1, $1.part.bundleId, $1.part.partNumber)
        }).first else {
          guard needsPhysical else { return }
          needsPhysical = false
          try await reporter.report(generation: evidence.generation,
            rows: evidence.rows(direction: "download", transferred: transferred(upload: false)))
          try check()
          continue
        }
        let selected = eligible.filter { $0.upload == first.upload }
        var bytes: Int64 = 0, nanoseconds: UInt64 = 0
        for id in selected {
          guard let sample = samples[id], let part = evidence.parts[id.part], sample.bytes == part.bytes else {
            throw ArrivalFailure.checksumMismatch
          }
          bytes = try BackendArrivalTransferEvidence.add(bytes, sample.bytes)
          let sum = nanoseconds.addingReportingOverflow(sample.elapsedNanoseconds)
          guard !sum.overflow else { throw ArrivalFailure.invalidWire }
          nanoseconds = sum.partialValue
        }
        guard bytes > 0, nanoseconds > 0 else { return }
        let milliseconds = nanoseconds / 1_000_000 + (nanoseconds % 1_000_000 == 0 ? 0 : 1)
        guard milliseconds <= UInt64(CloudArrivalWire.maximumSafeInteger) else { throw ArrivalFailure.invalidWire }
        let rows = try evidence.rows(direction: first.upload ? "upload" : "download", transferred: transferred(upload: first.upload))
        guard let time = selected.compactMap({ observedAt[$0] }).max() else { throw ArrivalFailure.invalidWire }
        let sample = ArrivalProgressSample(at: time, transferredBytes: try .init(bytes), activeMilliseconds: Int64(milliseconds))
        try check()
        // W7 persists an exact signed batch before delivery. An uncertain delivery
        // is retried by THAT journal, never converted into another fresh rate sample.
        pending.subtract(selected)
        try await reporter.measuredReport(generation: evidence.generation, rows: rows,
          direction: first.upload ? "upload" : "download", sample: sample)
        try check()
      }
    } catch { failure = error }
  }

  public func stop() async {
    stopped = true
    let running = worker
    let pendingPreparations = Array(preparations.values)
    for task in pendingPreparations { task.cancel() }
    running?.cancel()
    for task in pendingPreparations { _ = await task.result }
    await running?.value
    worker = nil
    evidence = nil
    samples.removeAll(); pending.removeAll(); observedAt.removeAll(); preparations.removeAll()
  }
}
