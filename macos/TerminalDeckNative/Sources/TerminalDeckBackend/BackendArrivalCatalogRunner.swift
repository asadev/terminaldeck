import Foundation
import TerminalDeckNativeCore

/// One event-driven reader for the authenticated account catalogue. Unknown is never empty.
public actor BackendArrivalCatalogRunner {
  public struct Applied: Sendable {
    public let index: ArrivalVerifiedIndex
    public let result: ArrivalReceiveResult
    public init(index: ArrivalVerifiedIndex, result: ArrivalReceiveResult) { self.index = index; self.result = result }
  }
  public enum State: Equatable, Sendable {
    case idle, checking, unknown, unavailable, stopped
    case current(generation: ArrivalCounter, requiredSetComplete: Bool, placed: Int, waiting: Int)
  }
  public struct Ports: Sendable {
    public let read: @Sendable () async throws -> ArrivalIndexAnswer
    public let consume: @Sendable (ArrivalIndexAnswer) async throws -> Applied
    public let current: @Sendable () async throws -> Bool
    public let changed: @Sendable (State) async -> Void
    public init(read: @escaping @Sendable () async throws -> ArrivalIndexAnswer,
      consume: @escaping @Sendable (ArrivalIndexAnswer) async throws -> Applied,
      current: @escaping @Sendable () async throws -> Bool,
      changed: @escaping @Sendable (State) async -> Void = { _ in }) {
      self.read = read; self.consume = consume; self.current = current; self.changed = changed
    }
  }

  private let ports: Ports
  private var generation = 0
  private var pending: (id: UUID, task: Task<Applied, Error>)?
  public private(set) var state: State = .idle
  public private(set) var applied: Applied?
  public init(ports: Ports) { self.ports = ports }

  /// Concurrent page/reconnect calls join the same read. Further service events can request a
  /// new pass explicitly; construction, the off path and idle time have no remote work.
  @discardableResult
  public func refresh() async throws -> State {
    guard state != .stopped else { throw CancellationError() }
    let token = generation
    let work: (id: UUID, task: Task<Applied, Error>)
    if let pending { work = pending }
    else {
      let ports = ports
      work = (UUID(), Task {
        try Task.checkCancellation()
        guard try await ports.current() else { throw CancellationError() }
        let answer = try await ports.read()
        try Task.checkCancellation()
        guard try await ports.current() else { throw CancellationError() }
        let applied = try await ports.consume(answer)
        guard applied.index.projectId == nil, applied.index.generation == answer.generation,
          applied.index.inventory == answer.inventory else { throw ArrivalFailure.checksumMismatch }
        try Task.checkCancellation()
        guard try await ports.current() else { throw CancellationError() }
        return applied
      })
      pending = work
      state = .checking
      await ports.changed(.checking)
    }
    do {
      let result = try await work.task.value
      try Task.checkCancellation()
      guard generation == token, state != .stopped else { throw CancellationError() }
      // Only the waiter that owns this read announces its result, avoiding duplicate reports.
      if pending?.id == work.id {
        pending = nil
        applied = result
        let complete = ArrivalWholeSetProof.requiredSetIsComplete(index: result.index, result: result.result)
        state = .current(generation: result.index.generation, requiredSetComplete: complete,
          placed: result.result.receipts.count,
          waiting: result.result.retained.count)
        await ports.changed(state)
      }
      return state
    } catch {
      guard generation == token, state != .stopped else { throw CancellationError() }
      if pending?.id == work.id {
        pending = nil
        if case ArrivalFailure.remote(status: 404, detail: _) = error { state = .unknown }
        else { state = .unavailable }
        // Keep the last verified cut for retry/retention; never report it as the current target.
        await ports.changed(state)
      }
      if case ArrivalFailure.remote(status: 404, detail: _) = error { return state }
      throw error
    }
  }

  public func stop() async {
    guard state != .stopped else { return }
    generation += 1
    state = .stopped
    pending?.task.cancel(); pending = nil
    applied = nil
    await ports.changed(.stopped)
  }
}
