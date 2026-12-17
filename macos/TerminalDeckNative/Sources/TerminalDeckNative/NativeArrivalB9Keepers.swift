import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

@MainActor
enum NativeArrivalB9Keepers {
  static func recordDisposition(_ entry: ArrivalEntry,
    owners: NativeArrivalB1Files.AccountOwners,
    lifetime: CloudArrivalWriteLifetime) async throws -> ArrivalLocalDisposition {
    try lifetime.check()
    let enabled: Bool
    if entry.kind == "memory", entry.payload.raw["row"].string == CloudSyncChoices.accountMarksRow {
      enabled = true
    } else if let choice = NativeArrivalW8DeleteFactory.choice(for: entry.kind) {
      if let root = NativeCloudSyncChoices.shared.dataRoot {
        enabled = NativeCloudSyncChoices.isOn(choice, dataRoot: root)
      } else { throw ArrivalFailure.unavailable }
    } else { throw ArrivalReceiveFailure.unsupportedPlacement }
    guard enabled else { return .syncOff }
    let lease = BackendArrivalW8Delete.Lease(account: lifetime, attachment: lifetime)
    let mark: CloudDeleteMark?
    switch entry.kind {
    case "memory":
      guard entry.payloadType == "td-arrival-owned-record-1" else { throw ArrivalFailure.unavailable }
      let operation = try CloudWire.decode(CloudOperation.self,
        from: CloudWire.canonical(CloudValue(entry.payload.raw["legacyOperation"])))
      if operation.source.recordId.hasPrefix("file/") {
        guard let store = await NativeCloudFileOps.store() else { throw ArrivalFailure.unavailable }
        mark = try await store.arrivalW8Mark(path: String(operation.source.recordId.dropFirst(5)), lease: lease)
      } else { mark = nil }
    case "seats", "agents":
      guard let owner = owners.records?.agents else { throw ArrivalFailure.unavailable }
      mark = try await owner.arrivalW8Mark(entry, lease: lease)
    case "tasks":
      guard let owner = owners.kinds?.tasks else { throw ArrivalFailure.unavailable }
      mark = try await owner.arrivalW8Mark(entry, lease: lease)
    case "settings": mark = nil
    default: throw ArrivalReceiveFailure.unsupportedPlacement
    }
    try lifetime.check()
    return BackendArrivalRecords.localDisposition(mark, syncEnabled: true)
  }

  static func history(_ context: NativeArrivalWaveContext,
    authority: BackendArrivalW5Browser.Authority) async throws -> BackendArrivalB7HistoryOwner {
    try await context.shared.check()
    _ = try await NativeArrivalB1Files.accountOwners(context)
    guard let store = context.recordOwners?.taskStore else { throw ArrivalFailure.unavailable }
    return .init(categories: [.taskRun], inventory: {
      try await authority.check()
      return try await store.arrivalHistoryInventory(keyEpoch: context.shared.capabilities.unlock.brainEpoch, authority: authority,
        enabled: { NativeCloudSyncChoices.isOn(.tasks, dataRoot: context.dataRoot) })
    }, filesVerified: { record in
      try await authority.check()
      guard record.category == .taskRun else { throw ArrivalFailure.unavailable }
      guard record.files.isEmpty || record.value.raw["task_id"].string != nil else { throw ArrivalFailure.unavailable }
      let delivery = try await store.arrivalLinkDelivery()
      for file in record.files {
        _ = try await delivery.reopen("task:" + (record.value.raw["task_id"].string ?? ""), .init(kind: .attachment, id: file))
      }
      return true
    }, mergeRetaining: { restoration in
      try await authority.check()
      return try await store.arrivalHistoryMerge(restoration, authority: authority,
        enabled: { NativeCloudSyncChoices.isOn(.tasks, dataRoot: context.dataRoot) })
    }, verify: { restoration in
      try await authority.check()
      return try await store.arrivalHistoryVerify(restoration, authority: authority,
        enabled: { NativeCloudSyncChoices.isOn(.tasks, dataRoot: context.dataRoot) })
    }, removal: { _ in
      // Removal needs W8's verified acceptance context, not just an untrusted action timestamp.
      throw BackendArrivalW8Delete.Failure.unavailable
    }, changes: {
      try await authority.check()
      let changes = await store.cloudTaskNotices()
      return AsyncThrowingStream { continuation in
        let task = Task {
          for await _ in changes {
            do { try await authority.check(); continuation.yield("app-history") }
            catch { continuation.finish(throwing: error); return }
          }
          continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
      }
    })
  }

  /// B10's sole-owned tool-door composition must pass its existing door through this adapter.
  /// Resolver installation does no IO; each call resolves the real current witnessed actor.
  static func deletionDoor(_ context: NativeArrivalWaveContext,
    existing: BackendCloudDeleteDoor) -> BackendCloudDeleteDoor {
    var door = existing
    door.attributedActor = { call in
      try await context.shared.check()
      let actor = try await NativeArrivalB10Bindings.deletionActor(context, call: call)
      try await context.shared.check()
      return actor
    }
    return door
  }

  static func manual(_ context: NativeArrivalWaveContext,
    owners: NativeArrivalB1Files.AccountOwners, lease: BackendArrivalW8Delete.Lease) -> BackendArrivalComposition.ManualAccess {
    .init(owners: {
      try await context.shared.check()
      var routes: [String: any CloudDeleteOwning] = [:]
      if let memory = await NativeCloudFileOps.store() { routes["memory"] = memory }
      if let agents = owners.records?.agents { routes["agent"] = agents }
      if let projects = owners.records?.projects { routes["project"] = projects }
      if let tasks = owners.kinds?.tasks { routes["task"] = tasks }
      return routes
    }, contents: {
      try await context.shared.check()
      var rows: [BackendCloudContents.Item] = []
      if let memory = await NativeCloudFileOps.store() { rows += try await memory.arrivalManualContents() }
      if let agents = owners.records?.agents { rows += try await agents.arrivalManualContents() }
      if let projects = owners.records?.projects { rows += try await projects.arrivalManualContents() }
      if let tasks = owners.kinds?.tasks { rows += try await tasks.arrivalManualContents() }
      try await context.shared.check()
      return rows
    }, open: { presented, version in
      let id = BackendArrivalB9KeeperTransactions.ownerItemId(presented)
      try await context.shared.check()
      if id.hasPrefix("memory:"), let memory = await NativeCloudFileOps.store() {
        return try await memory.arrivalManualOpen(id, version: version)
      }
      if id.hasPrefix("agent:") || id.hasPrefix("instruction:") {
        guard let owner = owners.records?.agents else { throw ArrivalFailure.unavailable }
        return try await owner.arrivalManualOpen(id, version: version)
      }
      if id.hasPrefix("task:") {
        guard let owner = owners.kinds?.tasks else { throw ArrivalFailure.unavailable }
        return try await owner.arrivalManualOpen(id, version: version)
      }
      if id.hasPrefix("project:") {
        guard let owner = owners.records?.projects else { throw ArrivalFailure.unavailable }
        return try await owner.arrivalManualOpen(id, version: version)
      }
      return nil
    }, useVersion: { presented, version in
      let item = BackendArrivalB9KeeperTransactions.ownerItemId(presented)
      try await context.shared.check()
      let owner: any BackendArrivalW8DeleteWriter
      if item.hasPrefix("memory:"), let memory = await NativeCloudFileOps.store() { owner = memory }
      else if item.hasPrefix("agent:") || item.hasPrefix("instruction:"), let agents = owners.records?.agents { owner = agents }
      else if item.hasPrefix("task:"), let tasks = owners.kinds?.tasks { owner = tasks }
      else if item.hasPrefix("project:"), let projects = owners.records?.projects { owner = projects }
      else { throw BackendArrivalW8Delete.Failure.missingOwner }
      guard case .done = try await owner.arrivalW8Perform(.useVersion(item, version), lease: lease) else {
        throw BackendArrivalW8Delete.Failure.unexpectedAnswer
      }
      try await context.shared.check()
    })
  }
}
