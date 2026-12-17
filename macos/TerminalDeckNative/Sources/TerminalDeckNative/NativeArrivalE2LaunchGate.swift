import Foundation

/// Discovery is shared, while each launch still checks its own actual requirements afterwards.
actor NativeArrivalE2LaunchGate {
  private var work: (UUID, Task<Void, Never>)?
  private var waiting: [UUID: CheckedContinuation<Void, Error>] = [:]
  private var stopped = false
  var pendingCount: Int { waiting.count }
  func wait(_ prepare: @escaping @Sendable () async throws -> Void) async throws {
    try Task.checkCancellation()
    guard !stopped else { throw CancellationError() }
    let id = UUID()
    try await withTaskCancellationHandler(operation: {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        if stopped || Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
        waiting[id] = continuation
        if work == nil {
          let token = UUID()
          let task = Task<Void, Never> { [weak self] in
            let result: Result<Void, Error>
            do { try await prepare(); result = .success(()) }
            catch { result = .failure(error) }
            await self?.finish(token, result)
          }
          work = (token, task)
        }
      }
    }, onCancel: { Task { await self.cancel(id) } })
  }
  private func cancel(_ id: UUID) { waiting.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
  private func finish(_ token: UUID, _ result: Result<Void, Error>) {
    guard !stopped, work?.0 == token else { return }
    work = nil
    let callers = waiting.values; waiting.removeAll()
    for caller in callers { caller.resume(with: result) }
  }
  func stop() {
    stopped = true
    work?.1.cancel(); work = nil
    let callers = waiting.values; waiting.removeAll()
    for caller in callers { caller.resume(throwing: CancellationError()) }
  }
}
