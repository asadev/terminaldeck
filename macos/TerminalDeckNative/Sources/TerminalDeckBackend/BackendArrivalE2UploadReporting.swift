import Foundation
import TerminalDeckNativeCore

/// The source work owns its failure; an unavailable scan never produces an empty/success report.
/// This port carries no item names, paths, credential values or arbitrary error descriptions.
public actor BackendArrivalE2UploadReporting {
  public struct Status: Equatable, Sendable {
    public enum Phase: Equatable, Sendable { case capturing, sending, published, waiting, stopped }
    public let phase: Phase
    public let failedKinds: Set<String>
    public init(phase: Phase, failedKinds: Set<String> = []) { self.phase = phase; self.failedKinds = failedKinds }
  }
  private let changed: @Sendable (Status) async -> Void
  private var failures = Set<String>()
  private var capturedKinds = Set<String>()
  private var stopped = false
  private struct Transfers: Sendable {
    let subject: String
    let samples: BackendArrivalTransferSamples
    let lifetime: CloudArrivalWriteLifetime
    let index: @Sendable () async throws -> ArrivalVerifiedIndex?
  }
  private let transfers: Transfers?
  private var transferWork: [UUID: Task<Void, Error>] = [:]
  private enum TransferWork { @TaskLocal static var current: UUID? }
  public init(changed: @escaping @Sendable (Status) async -> Void) {
    self.changed = changed
    transfers = nil
  }

  /// G53 supplies this same attachment's authenticated full-account catalog and G36 sink.
  /// Construction subscribes to nothing; the engine owns the G54/G55 observation tokens.
  public init(changed: @escaping @Sendable (Status) async -> Void,
    subject: String, samples: BackendArrivalTransferSamples, lifetime: CloudArrivalWriteLifetime,
    index: @escaping @Sendable () async throws -> ArrivalVerifiedIndex?) throws {
    try CloudArrivalWire.uuid(subject)
    self.changed = changed
    transfers = .init(subject: subject, samples: samples, lifetime: lifetime, index: index)
  }

  /// Called only from this sender's G54 subscription. Capture/pack counts cannot enter here.
  /// G36 alone maps immutable ciphertext identities onto signed catalog progress rows.
  public func recordTransfer(_ sample: ArrivalTransferSample) async throws {
    try check()
    guard let transfers else { throw ArrivalFailure.unavailable }
    try transfers.lifetime.check()
    guard case .upload = sample.direction else { throw ArrivalFailure.invalidWire }
    try CloudArrivalWire.uuid(sample.bundleId)
    guard (1...CloudArrivalWire.maximumParts).contains(sample.partNumber),
      sample.bytes > 0, sample.elapsedNanoseconds > 0 else { throw ArrivalFailure.invalidWire }
    try await transferOperation {
      let index = try await self.transferIndex(transfers)
      await transfers.samples.record(sample)
      try await self.checkTransfers(transfers)
      guard let index else { throw ArrivalFailure.unavailable }
      try await transfers.samples.report(generation: index.generation, index: index, result: nil)
      try await self.checkTransfers(transfers)
    }
  }

  /// Also called after a verified catalog publication selects newly uploaded parts. A sample
  /// arriving before that selection stays with G36; an absent index never becomes zero inventory.
  public func reportTransfers() async throws {
    try check()
    guard let transfers else { throw ArrivalFailure.unavailable }
    try transfers.lifetime.check()
    try await transferOperation {
      guard let index = try await self.transferIndex(transfers) else { throw ArrivalFailure.unavailable }
      try await transfers.samples.report(generation: index.generation, index: index, result: nil)
      try await self.checkTransfers(transfers)
    }
  }

  private func checkTransfers(_ transfers: Transfers) throws {
    try check()
    try transfers.lifetime.check()
  }

  private func transferIndex(_ transfers: Transfers) async throws -> ArrivalVerifiedIndex? {
    try checkTransfers(transfers)
    let index = try await transfers.index()
    try checkTransfers(transfers)
    if let index {
      guard index.isForAccount(transfers.subject), index.projectId == nil,
        index.scanComplete, index.inventory.complete else { throw ArrivalReceiveFailure.invalidIndex }
    }
    return index
  }

  private func transferOperation(_ operation: @escaping @Sendable () async throws -> Void) async throws {
    try check()
    let id = UUID()
    let task = Task {
      try await TransferWork.$current.withValue(id) {
        try Task.checkCancellation()
        try await operation()
      }
    }
    transferWork[id] = task
    defer { transferWork[id] = nil }
    try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    try check()
  }

  private func announce(_ phase: Status.Phase) async {
    guard !stopped else { return }
    await changed(.init(phase: failures.isEmpty ? phase : .waiting, failedKinds: failures))
  }
  public func stop() async {
    let announceStop = !stopped
    stopped = true
    let pending = transferWork
    for task in pending.values { task.cancel() }
    for (id, task) in pending where id != TransferWork.current { _ = await task.result }
    // This adapter does not stop the shared G36/W7 sink or the receiver's observation.
    if announceStop { await changed(.init(phase: .stopped, failedKinds: failures)) }
  }
  private func check() throws {
    try Task.checkCancellation()
    guard !stopped else { throw CancellationError() }
  }

  /// Wrapping the real source Ports preserves its journal, packer, union publisher and retry
  /// ownership. A failed transport remains pending in SourceBatch; no second pump is created.
  public nonisolated func wrapping(_ ports: BackendArrivalSourceBatch.Ports) -> BackendArrivalSourceBatch.Ports {
    .init(check: { try await self.check(); try await ports.check() }, known: {
      try await self.check()
      let known = try await ports.known()
      try await self.check()
      return known
    },
      capture: { changes in
        try await self.check()
        await self.announce(.capturing)
        do {
          let entries = try await ports.capture(changes)
          try await self.check()
          await self.captured(Set(changes.map(\.kind)))
          return entries
        } catch is CancellationError { throw CancellationError() }
        catch {
          await self.failed(Set(changes.map(\.kind)))
          throw error
        }
      }, pack: { entries, known in
        try await self.check()
        await self.announce(.sending)
        do {
          let packed = try await ports.pack(entries, known)
          try await self.check()
          return packed
        } catch is CancellationError { throw CancellationError() }
        catch {
          await self.transferFailed(Set(entries.map(\.kind)))
          throw error
        }
      }, publish: { entries in
        try await self.check()
        do {
          try await ports.publish(entries)
          try await self.check()
          await self.published()
        } catch is CancellationError { throw CancellationError() }
        catch {
          await self.transferFailed(Set(entries.map(\.kind)))
          throw error
        }
      })
  }
  private func captured(_ kinds: Set<String>) { capturedKinds.formUnion(kinds) }
  private func failed(_ kinds: Set<String>) async {
    guard !stopped else { return }
    failures.formUnion(kinds)
    capturedKinds.subtract(kinds)
    await announce(.waiting)
  }
  private func transferFailed(_ kinds: Set<String>) async {
    await failed(kinds.union(capturedKinds))
  }
  private func published() async {
    // A successful scan alone does not acknowledge an upload. Zero-row captures still name
    // their kind, and known entries in a union cannot clear an unrelated failed capture.
    failures.subtract(capturedKinds)
    capturedKinds.removeAll()
    await announce(.published)
  }
}
