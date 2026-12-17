import Foundation

/// The Cloud setup at app start (26 Nov, MacBook: "Cloud setup on this Mac failed: unavailable" at every launch since
/// 25 Nov, after which nothing past the failing step was set up and 30,486 packs waited for kinds this Mac did not take).
/// Two rules:
/// - one kind failing never stops the kinds after it: every step is tried, in order, and each failure is named;
/// - a failed setup is tried again until it works, with a growing pause that stops growing at ten minutes (before,
///   it gave up after six tries).
public enum CloudSetupSteps {
  /// Seconds before try number `attempt` (0-based): 10, 30, 60, 120, 300, then 600 for ever.
  public static let retryDelays: [UInt64] = [10, 30, 60, 120, 300, 600]
  public static func retryDelay(attempt: Int) -> UInt64 {
    retryDelays[min(max(0, attempt), retryDelays.count - 1)]
  }
  /// Runs every step in order. A step that throws is reported with its name (`report`) and the next step still runs.
  /// A cancellation stops at once (a stop or sign-out wins) and is passed up. Returns the first failure, nil when
  /// every step worked.
  public static func run(_ steps: [(name: String, run: @Sendable () async throws -> Void)],
                         report: @Sendable (String, any Error) -> Void) async throws -> (any Error)? {
    var first: (any Error)?
    for step in steps {
      do { try await step.run() }
      catch is CancellationError { throw CancellationError() }
      catch {
        report(step.name, error)
        if first == nil { first = error }
      }
    }
    return first
  }
}
