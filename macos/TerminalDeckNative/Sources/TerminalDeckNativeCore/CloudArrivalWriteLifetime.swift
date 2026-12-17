import Foundation

/// Revocation and a synchronous owner commit share one lock. A suspended operation cannot
/// cross an account change and then acquire a writer for the old identity.
public final class CloudArrivalWriteLifetime: @unchecked Sendable {
  // Actual owners can check the same authority again inside their synchronous commit.
  // Other threads still wait for that commit before revoking it.
  private let lock = NSRecursiveLock()
  private var active = true
  @TaskLocal public static var current: CloudArrivalWriteLifetime?

  public init() {}

  public var isActive: Bool {
    lock.lock(); defer { lock.unlock() }
    return active
  }

  public func invalidate() {
    lock.lock()
    defer { lock.unlock() }
    active = false
  }

  public func check() throws { try withMutation {} }

  public func withMutation<T>(_ operation: () throws -> T) throws -> T {
    lock.lock()
    defer { lock.unlock() }
    guard active, !Task.isCancelled else { throw CancellationError() }
    return try operation()
  }

  /// Legacy callers retain their existing behavior. Only Arrival's production factories
  /// install this authority, and the actual writer holds it through its synchronous commit.
  public static func withCurrentMutation<T>(_ operation: () throws -> T) throws -> T {
    if let current { return try current.withMutation(operation) }
    return try operation()
  }
}
