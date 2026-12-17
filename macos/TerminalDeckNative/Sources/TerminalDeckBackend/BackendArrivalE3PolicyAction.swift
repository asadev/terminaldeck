import TerminalDeckNativeCore

/// The existing approved action runs inside E3's one policy transaction. A concurrent
/// action cannot change the legacy choice and then lose E3's writer to another request.
public enum BackendArrivalE3PolicyAction {
  private enum Incomplete: Error { case legacyNotCarried }
  public static func perform(_ strict: Bool, recovery: BackendArrivalE3Recovery,
    legacy: CloudRecoveryPolicyLegacyChange) async throws -> Bool {
    do {
      _ = try await recovery.setStrictPolicy(strict, authorize: { _ in
        guard try await legacy.apply() else { throw Incomplete.legacyNotCarried }
      })
      return true
    } catch Incomplete.legacyNotCarried { return false }
  }
}
