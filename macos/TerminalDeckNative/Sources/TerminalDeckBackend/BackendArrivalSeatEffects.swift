import Foundation
import TerminalDeckNativeCore

/// Uses the retained project and history writers. No legacy nonthrowing callback can
/// stand in for these writers: each one acquires the original lease at its final save.
public enum BackendArrivalSeatEffects {
  struct Owner: Sendable {
    let registry: BackendPROJRegistry
    let store: BackendTaskStore
  }
  @TaskLocal static var owner: Owner?

  public static func remove(_ entry: ArrivalEntry, actor: CloudDeleteActor,
    lease: BackendArrivalW8Delete.Lease,
    commit: @Sendable () async throws -> Void) async throws {
    try lease.check()
    guard ["seats", "agents"].contains(entry.kind),
      let id = BackendCloudLeanAgents.agentKind.id(of: entry.recordId) else {
      throw BackendArrivalW8Delete.Failure.invalidAuthority
    }
    guard let owner else { throw BackendArrivalW8Delete.Failure.missingWriterLease }
    try await owner.store.retireAgentHistory(id)
    _ = try await owner.registry.arrivalClearAgentLead(id, entry: entry, lease: lease)
    try await commit()
  }

  /// Dynamic scope crosses actor awaits, but no lock does. Both actual writers call
  /// this inside their synchronous write, including the original caller's grant.
  static func withMutation<T>(agentIDs: [String], operation: () throws -> T) throws -> T {
    guard let lease = BackendArrivalB9KeeperTransactions.lease else { return try operation() }
    let expected = BackendArrivalB9KeeperTransactions.expected
    return try lease.withMutation {
      try lease.require(expected)
      guard !expected.isEmpty, agentIDs.allSatisfy({ id in
        expected.contains { ["seats", "agents"].contains($0.kind) && $0.recordId == "agent:" + id }
      }) else { throw BackendArrivalW8Delete.Failure.changed }
      return try operation()
    }
  }
}
