import Foundation
import TerminalDeckNativeCore

/// Source failures retain their work, not an empty inventory. Only events or an explicit retry
/// open another ten-second window; receiving an unchanged version cannot feed an upload loop.
public actor BackendArrivalSourceBatch {
  public enum State: Equatable, Sendable { case idle, queued, sending, failed(Set<String>), stopped }
  public struct Ports: Sendable {
    public let check: @Sendable () async throws -> Void
    public let known: @Sendable () async throws -> [ArrivalEntry]?
    public let capture: @Sendable (Set<ArrivalSourceChange>) async throws -> [ArrivalEntry]
    public let pack: @Sendable ([ArrivalEntry], [ArrivalEntry]) async throws -> [ArrivalEntry]
    public let publish: @Sendable ([ArrivalEntry]) async throws -> Void
    public init(check: @escaping @Sendable () async throws -> Void,
      known: @escaping @Sendable () async throws -> [ArrivalEntry]?,
      capture: @escaping @Sendable (Set<ArrivalSourceChange>) async throws -> [ArrivalEntry],
      pack: @escaping @Sendable ([ArrivalEntry], [ArrivalEntry]) async throws -> [ArrivalEntry],
      publish: @escaping @Sendable ([ArrivalEntry]) async throws -> Void) {
      self.check = check; self.known = known; self.capture = capture; self.pack = pack; self.publish = publish
    }
  }
  /// Scoped reads/packing/publication have no account-wide fallback. The runtime supplies
  /// these from the same retained owners, and keeps G35 inside their final commits too.
  public struct ScopedPorts: Sendable {
    public let check: @Sendable (BackendArrivalB10Scope) async throws -> Void
    public let known: @Sendable (BackendArrivalB10Scope) async throws -> [ArrivalEntry]?
    public let pack: @Sendable ([ArrivalEntry], [ArrivalEntry], BackendArrivalB10Scope) async throws -> [ArrivalEntry]
    public let publish: @Sendable ([ArrivalEntry], BackendArrivalB10Scope) async throws -> Void
    public init(check: @escaping @Sendable (BackendArrivalB10Scope) async throws -> Void = { scope in
        try scope.withCurrentGrant {}
      }, known: @escaping @Sendable (BackendArrivalB10Scope) async throws -> [ArrivalEntry]?,
      pack: @escaping @Sendable ([ArrivalEntry], [ArrivalEntry], BackendArrivalB10Scope) async throws -> [ArrivalEntry],
      publish: @escaping @Sendable ([ArrivalEntry], BackendArrivalB10Scope) async throws -> Void) {
      self.check = check; self.known = known; self.pack = pack; self.publish = publish
    }
  }
  @TaskLocal public static var retryScope: BackendArrivalB10Scope? = nil
  private struct ScopedWork: Sendable {
    let scope: BackendArrivalB10Scope
    var changes: Set<ArrivalSourceChange>
  }
  private let scoped: ScopedPorts?
  private var scopedPending: [UUID: ScopedWork] = [:]
  private var stopWaiters: [CheckedContinuation<Void, Never>] = []
  private let ports: Ports
  private let sleep: CloudArrivalSender.Sleep
  private var coalescer: ArrivalEventCoalescer?
  private var pending = Set<ArrivalSourceChange>()
  private var flushing = false
  private var rerun = false
  private var followUp: Task<Void, Never>?
  public private(set) var failures: [String: String] = [:]
  public private(set) var state: State = .idle
  public init(ports: Ports, sleep: @escaping CloudArrivalSender.Sleep = { try await Task.sleep(for: .milliseconds($0)) }) {
    self.ports = ports; self.scoped = nil; self.sleep = sleep
  }
  public init(ports: Ports, scoped: ScopedPorts?, sleep: @escaping CloudArrivalSender.Sleep = { try await Task.sleep(for: .milliseconds($0)) }) {
    self.ports = ports; self.scoped = scoped; self.sleep = sleep
  }
  private func window() -> ArrivalEventCoalescer {
    if let coalescer { return coalescer }
    let made = ArrivalEventCoalescer(sleep: sleep, deliver: { [weak self] changes in await self?.deliver(changes) })
    coalescer = made
    return made
  }
  public func changed(_ event: ArrivalSourceChange) async {
    guard state != .stopped else { return }
    pending.insert(event)
    state = .queued
    await window().changed(event)
  }
  /// Keep the captured RPC, grant revision, and all optional selections together. Two
  /// different restricted calls can share a timer, never a capture or authority context.
  public func changed(_ event: ArrivalSourceChange, scope: BackendArrivalB10Scope) async throws {
    try running()
    guard let scoped else { throw ArrivalFailure.unavailable }
    try await scoped.check(scope)
    try running()
    if let project = event.projectId, let projects = scope.projects, !projects.contains(project) {
      throw ArrivalFailure.identityMismatch
    }
    let existing = scopedPending.first { _, work in
      do { try work.scope.requireSame(scope); return true } catch { return false }
    }?.key
    let id = existing ?? UUID()
    var work = scopedPending[id] ?? ScopedWork(scope: scope, changes: [])
    work.changes.insert(event); scopedPending[id] = work
    state = .queued
    await window().changed(event)
  }
  private func running() throws {
    try Task.checkCancellation()
    guard state != .stopped else { throw CancellationError() }
  }
  private func deliver(_ changes: Set<ArrivalSourceChange>) async {
    guard state != .stopped else { return }
    // Every event is already recorded in its own queue before entering the coalescer.
    if flushing { rerun = true; return }
    await Self.$retryScope.withValue(nil) { await flush() }
  }
  public func retry() async {
    guard state != .stopped else { return }
    if flushing { rerun = true; return }
    await Self.$retryScope.withValue(nil) { await flush() }
  }
  private func flush() async {
    guard !flushing, !pending.isEmpty || !scopedPending.isEmpty, state != .stopped else { return }
    flushing = true
    defer {
      flushing = false
      let waiters = stopWaiters; stopWaiters.removeAll()
      for waiter in waiters { waiter.resume() }
      if rerun, state != .stopped {
        rerun = false
        followUp = Task { [weak self] in await self?.retry() }
      }
    }
    let requested = pending
    let requestedScopes = scopedPending
    pending.subtract(requested)
    scopedPending.removeAll()
    if !requested.isEmpty {
      await Self.$retryScope.withValue(nil) { await flushLegacy(requested) }
    }
    for (id, work) in requestedScopes {
      guard state != .stopped else { break }
      await flushScoped(id, work)
    }
    if state != .stopped {
      let failed = Set(pending.map(\.kind)).union(scopedPending.values.flatMap { $0.changes.map(\.kind) })
      state = failed.isEmpty ? .idle : .failed(failed)
    }
  }
  private func flushLegacy(_ requested: Set<ArrivalSourceChange>) async {
    var healthy = Set<ArrivalSourceChange>(), observed: [ArrivalEntry] = []
    do {
      try running(); try await ports.check(); try running()
      let known = try await ports.known()
      try running(); try await ports.check(); try running()
      for kind in Set(requested.map(\.kind)).sorted() {
        let changes = Set(requested.filter { $0.kind == kind })
        do {
          try running(); try await ports.check(); try running()
          let entries = try await ports.capture(changes)
          try running(); try await ports.check(); try running()
          observed += entries; healthy.formUnion(changes); failures[kind] = nil
        } catch is CancellationError { throw CancellationError() }
        catch {
          pending.formUnion(changes)
          failures[kind] = String(describing: type(of: error))
        }
      }
      try await ports.check()
      guard state != .stopped else { return }
      if healthy.isEmpty { state = .failed(Set(pending.map(\.kind))); return }
      let knownHashes = try Set((known ?? []).map { try BackendArrivalBatcher.logicalHash($0) })
      let unchanged: Bool
      if known != nil { unchanged = try observed.allSatisfy { knownHashes.contains(try BackendArrivalBatcher.logicalHash($0)) } }
      else { unchanged = false }
      if !unchanged {
        state = .sending
        let packed = try await ports.pack(observed, known ?? [])
        try await ports.check()
        guard state != .stopped else { return }
        try await ports.publish(packed)
        try await ports.check()
      }
      guard state != .stopped else { return }
      state = pending.isEmpty ? .idle : .failed(Set(pending.map(\.kind)))
    } catch {
      if state != .stopped {
        pending.formUnion(requested)
        state = .failed(Set(pending.map(\.kind)))
      }
    }
  }
  private func flushScoped(_ id: UUID, _ work: ScopedWork) async {
    guard let scoped else { return }
    var retry = Set<ArrivalSourceChange>()
    do {
      try running(); try await scoped.check(work.scope); try running()
      let known = try await scoped.known(work.scope)
      try running(); try await scoped.check(work.scope); try running()
      var observed: [ArrivalEntry] = [], healthy = Set<ArrivalSourceChange>()
      for kind in Set(work.changes.map(\.kind)).sorted() {
        let changes = Set(work.changes.filter { $0.kind == kind })
        do {
          try await scoped.check(work.scope); try running()
          let entries = try await Self.$retryScope.withValue(work.scope) { try await ports.capture(changes) }
          try running(); try await scoped.check(work.scope); try running()
          observed += entries; healthy.formUnion(changes)
        } catch is CancellationError { throw CancellationError() }
        catch { retry.formUnion(changes) }
      }
      if !healthy.isEmpty {
        let hashes = try Set((known ?? []).map { try BackendArrivalBatcher.logicalHash($0) })
        let unchanged: Bool
        if known != nil { unchanged = try observed.allSatisfy { hashes.contains(try BackendArrivalBatcher.logicalHash($0)) } }
        else { unchanged = false }
        if !unchanged {
          state = .sending
          try await scoped.check(work.scope); try running()
          let packed = try await scoped.pack(observed, known ?? [], work.scope)
          try running(); try await scoped.check(work.scope); try running()
          try await scoped.publish(packed, work.scope)
          try running(); try await scoped.check(work.scope); try running()
        }
      }
    } catch { retry = work.changes }
    guard state != .stopped else { return }
    if !retry.isEmpty {
      // New events arriving while this item awaited retain their own scope/revision.
      scopedPending[id] = ScopedWork(scope: work.scope, changes: retry)
    }
  }
  public func stop() async {
    state = .stopped; pending.removeAll(); scopedPending.removeAll()
    followUp?.cancel(); followUp = nil
    await coalescer?.cancel(); coalescer = nil
    if flushing { await withCheckedContinuation { stopWaiters.append($0) } }
  }
}
