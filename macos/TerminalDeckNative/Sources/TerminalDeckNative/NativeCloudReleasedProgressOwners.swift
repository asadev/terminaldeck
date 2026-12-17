import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Borrows the owners already running on the released account path. These reads join
/// the account's existing refresh; no timer or V2 content activation is installed.
enum NativeCloudReleasedProgressOwners {
  private static func bind(_ owner: String, to engine: any CloudOutboxPort, lifetime: CloudArrivalWriteLifetime,
                           read: @escaping CloudReleasedProgress.Read) async {
    // 15 Dec (SYNC-CPU.md): asked every two seconds while anything moves; the owners are read at their own pace.
    let pace = CloudReleasedProgressPace(read)
    await engine.bindPlacementProgress(owner: owner, read: {
      try lifetime.check()
      let rows = try await pace.rows()
      try lifetime.check()
      return rows
    })
  }

  static func bind(memory: DeckMemoryStore, to engine: any CloudOutboxPort, lifetime: CloudArrivalWriteLifetime) async {
    await bind("released-memory", to: engine, lifetime: lifetime) {
      [try await BackendCloudReleasedMeasurements.memory(memory)]
    }
  }

  static func bind(records: BackendCloudLeanRecords, to engine: any CloudOutboxPort, lifetime: CloudArrivalWriteLifetime) async {
    await bind("released-seats", to: engine, lifetime: lifetime) {
      guard records.agents != nil, let counts = await NativeCloudRecords.accountCounts(records) else { return [] }
      let listing = try await records.tools.counts()
      return [try .init(kind: .seats, here: Int64(counts.agentsHere), coming: Int64(counts.agentsArriving),
        complete: listing.waiting == 0, reason: listing.waiting == 0 ? nil : "waiting")]
    }
  }

  static func bind(boot: BackendCloudBootFiles, to engine: any CloudOutboxPort, lifetime: CloudArrivalWriteLifetime) async {
    await bind("released-rules", to: engine, lifetime: lifetime) { [try await boot.releasedPlacementMeasurement()] }
  }

  static func bind(kinds: BackendCloudKinds, to engine: any CloudOutboxPort, lifetime: CloudArrivalWriteLifetime) async {
    await bind("released-tasks", to: engine, lifetime: lifetime) {
      if let tasks = try await BackendCloudReleasedMeasurements.tasks(kinds) { return [tasks] }
      return []
    }
  }
}
