import Foundation
import TerminalDeckNativeCore

/// Memory is an inline owned-record payload. The existing catalog publisher seals/signs these
/// bodies in its fresh-head union; an old file list or a reused sealed slice is not that body.
public enum BackendArrivalMemoryRestoration {
  public static func restore(_ entry: ArrivalEntry,
    lease: BackendArrivalW8Delete.Lease,
    recover: @Sendable (ArrivalEntry) async throws -> ArrivalEntry) async throws -> ArrivalEntry {
    try lease.withMutation { try lease.require([entry]) }
    let original = try BackendArrivalB9KeeperTransactions.operation(entry)
    guard entry.kind == "memory", original.source.recordId.hasPrefix("file/") else {
      throw BackendArrivalW8Delete.Failure.invalidAuthority
    }
    let recovered = try await recover(entry)
    return try lease.withMutation {
      try lease.require([entry, recovered])
      let operation = try BackendArrivalB9KeeperTransactions.operation(recovered)
      guard recovered.kind == entry.kind, recovered.recordId == entry.recordId,
        recovered.projectId == entry.projectId, recovered.rootId == entry.rootId,
        recovered.versionId != entry.versionId, recovered.parents.contains(entry.versionId),
        recovered.storageClass == entry.storageClass, recovered.keyEpoch == entry.keyEpoch,
        recovered.platforms == entry.platforms, recovered.path == entry.path,
        recovered.slices.isEmpty, recovered.normalizedSha256 == nil,
        operation.source == original.source else { throw BackendArrivalW8Delete.Failure.changed }
      let bytes = try CloudWire.canonical(recovered.payload)
      guard recovered.rawBytes.value == Int64(bytes.count),
        recovered.rawSha256 == CloudSyncBytes.hash(bytes) else { throw CloudFailure.checksumMismatch }
      return recovered
    }
  }
}
