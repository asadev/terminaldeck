import Foundation

/// A cooperative cancellation signal alone cannot bound a stuck reader. Race its result against a
/// deadline, resume once, and cancel the losing operation without awaiting an uncooperative child.
enum BackendAgentDoorDeadline {
    private final class ResultGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }
        func finish(_ result: Result<T, Error>) {
            let waiting = lock.withLock { let value = continuation; continuation = nil; return value }
            waiting?.resume(with: result)
        }
    }
    static func run<T: Sendable>(seconds: Double, parent: BackendMCPCancellation,
                                _ operation: @escaping @Sendable (BackendMCPCancellation) async throws -> T) async throws -> T {
        let own = BackendMCPCancellation()
        let observer = parent.observe { own.cancel() }
        defer { parent.removeObserver(observer) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let gate = ResultGate<T>(continuation)
                let task = Task {
                    do {
                        guard !own.isCancelled else { throw CancellationError() }
                        gate.finish(.success(try await operation(own)))
                    } catch { gate.finish(.failure(error)) }
                }
                let timer = Task {
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    gate.finish(.failure(BackendDeckCoreSecurityRefusal(.timeout, "Still working. Retry with the same ticket or requestId.")))
                    own.cancel(); task.cancel()
                }
                let cancelled = own.observe {
                    gate.finish(.failure(CancellationError())); task.cancel(); timer.cancel()
                }
                Task {
                    _ = await task.result
                    timer.cancel(); own.removeObserver(cancelled)
                }
            }
        } onCancel: { own.cancel() }
    }
}
