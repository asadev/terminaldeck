import Foundation
import TerminalDeckNativeCore

/// An adapter may opt in only when its pages enumerate the full held record set, not an outbox.
public protocol BackendArrivalRecordCapturing: CloudDomainAdapter {
  nonisolated var arrivalRecordCapture: BackendArrivalRecords.Capture { get }
}

/// Adapts the existing account-bound record writers. Their clocks, field stamps, append rules and
/// read-back verification remain authoritative; arrival does not create a second store or merge engine.
public enum BackendArrivalRecords {
  /// These writers have different owners. A primary task lease cannot authorize a CRM copy,
  /// a connected-system edit or the task-configuration ledger's link bookkeeping.
  public enum TaskWriterUnavailable: String, Error, Equatable, Sendable {
    case primary, crm, system, link
  }

  /// Supply a full retained-source cut when a legacy adapter only exports its pending/own outbox.
  /// It must include imported and already-handed revisions with their original identities. This port
  /// reads the existing account's record journal; it never reauthors those revisions from visible text.
  public struct Capture: Sendable {
    public let inventory: @Sendable () async throws -> [CloudSourceInventory]
    public let pages: @Sendable (CloudSnapshotCut) async -> AsyncThrowingStream<CloudDomainSnapshot, Error>
    public init(inventory: @escaping @Sendable () async throws -> [CloudSourceInventory],
                pages: @escaping @Sendable (CloudSnapshotCut) async -> AsyncThrowingStream<CloudDomainSnapshot, Error>) {
      self.inventory = inventory
      self.pages = pages
    }
  }
  /// The task-file/history owners enumerate these separately from the legacy task row. They are
  /// required at composition so an old adapter's omitted attachments cannot look like an empty set.
  public struct TaskLinks: Sendable {
    public let comments: CloudValue
    public let attachments: [String]
    public let runHistory: [String]
    public init(comments: CloudValue, attachments: [String], runHistory: [String]) {
      self.comments = comments
      self.attachments = attachments
      self.runHistory = runHistory
    }
  }
  public struct Page: Sendable {
    public let entries: [ArrivalEntry]
    public let coverage: [CloudCoverage]
    public init(entries: [ArrivalEntry], coverage: [CloudCoverage]) {
      self.entries = entries
      self.coverage = coverage
    }
  }

  public struct Source: Sendable {
    public let kind: String
    public let adapter: any CloudDomainAdapter
    public let keyEpoch: Int
    public let taskLinks: (@Sendable (CloudOperation) throws -> TaskLinks)?
    public let taskPlacement: (@Sendable (String, TaskLinks) async throws -> Bool)?
    public let capture: Capture
    fileprivate typealias LifetimeWriter = @Sendable (CloudPreparedImport, CloudImportOrigin, CloudArrivalWriteLifetime) async throws -> CloudVerification
    fileprivate typealias AtomicTaskWriter = @Sendable (ArrivalEntry, CloudPreparedImport, CloudImportOrigin, TaskLinks, CloudArrivalWriteLifetime) async throws -> CloudVerification
    private var lifetimeWriter: LifetimeWriter?
    private let atomicTaskWriter: AtomicTaskWriter?
    fileprivate let taskLifetime: CloudArrivalWriteLifetime?
    public init(kind: String, adapter: any CloudDomainAdapter, keyEpoch: Int,
                taskLinks: (@Sendable (CloudOperation) throws -> TaskLinks)? = nil,
                taskPlacement: (@Sendable (String, TaskLinks) async throws -> Bool)? = nil, capture: Capture? = nil) throws {
      try self.init(kind: kind, adapter: adapter, keyEpoch: keyEpoch, taskLinks: taskLinks,
        taskPlacement: taskPlacement, capture: capture, atomicTaskWriter: nil, taskLifetime: nil)
    }

    fileprivate init(kind: String, adapter: any CloudDomainAdapter, keyEpoch: Int,
      taskLinks: (@Sendable (CloudOperation) throws -> TaskLinks)? = nil,
      taskPlacement: (@Sendable (String, TaskLinks) async throws -> Bool)? = nil, capture: Capture? = nil,
      atomicTaskWriter: AtomicTaskWriter?, taskLifetime: CloudArrivalWriteLifetime?) throws {
      guard ["memory", "seats", "settings", "tasks"].contains(kind), keyEpoch > 0 else { throw CloudFailure.invalidRequest }
      let rows = Set(adapter.inventoryRows)
      let allowed: Set<String>
      switch kind {
      case "memory": allowed = Set(CloudBrainMemoryFormat.inventoryRows)
      case "seats": allowed = ["I10"]
      case "settings": allowed = ["I21"]
      case "tasks": allowed = ["I12"]
      default: throw CloudFailure.invalidRequest
      }
      guard !rows.isEmpty, rows.isSubset(of: allowed) else { throw CloudFailure.unsupportedFormat }
      guard kind != "tasks" || (taskLinks != nil && (taskPlacement != nil || atomicTaskWriter != nil)) else { throw CloudFailure.unavailable }
      self.kind = kind
      self.adapter = adapter
      self.keyEpoch = keyEpoch
      self.taskLinks = taskLinks
      self.taskPlacement = taskPlacement
      self.atomicTaskWriter = atomicTaskWriter
      self.taskLifetime = taskLifetime
      self.capture = capture ?? (adapter as? any BackendArrivalRecordCapturing)?.arrivalRecordCapture ?? .init(
        inventory: { throw CloudFailure.unavailable },
        pages: { _ in AsyncThrowingStream { $0.finish(throwing: CloudFailure.unavailable) } })
    }

    fileprivate func withLifetimeWriter(_ writer: @escaping LifetimeWriter) -> Self {
      var source = self
      source.lifetimeWriter = writer
      return source
    }

    /// An arbitrary legacy adapter cannot assert this capability. Only the production factories
    /// below opt in, after binding the actual writer's synchronous account fence.
    public func apply(_ entry: ArrivalEntry, origin: CloudImportOrigin,
      lifetime: CloudArrivalWriteLifetime) async throws -> CloudVerification {
      guard lifetimeWriter != nil || atomicTaskWriter != nil else { throw ArrivalReceiveFailure.unsupportedPlacement }
      try lifetime.check()
      try taskLifetime?.check()
      return try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
        try await apply(entry, origin: origin)
      }
    }

    public func inventory() async throws -> [CloudSourceInventory] {
      try taskLifetime?.check()
      let inventory = try await capture.inventory()
      try taskLifetime?.check()
      guard !inventory.isEmpty, Set(inventory.map(\.inventoryRow)) == Set(adapter.inventoryRows),
            Set(inventory.map { $0.inventoryRow + ":" + $0.sourceId }).count == inventory.count,
            inventory.allSatisfy({ $0.items >= 0 && $0.bytes >= 0 }) else { throw CloudFailure.unavailable }
      return inventory
    }

    /// Pull-driven pages preserve the memory owner's bounded snapshot. A failed/omitted coverage page
    /// never becomes an explicit zero. No background task, watcher or upload starts here.
    public func pages(cut: CloudSnapshotCut) async -> AsyncThrowingStream<Page, Error> {
      do {
        let sources = try await inventory()
        guard sources.allSatisfy({ $0.complete && $0.blockedReasons.isEmpty }) else { throw CloudFailure.unavailable }
        let expected = Dictionary(uniqueKeysWithValues: sources.map { ($0.inventoryRow + ":" + $0.sourceId, $0) })
        let reader = Reader(source: self, pages: await capture.pages(cut), expected: expected)
        return AsyncThrowingStream(unfolding: { try await reader.next() })
      } catch { return AsyncThrowingStream { $0.finish(throwing: error) } }
    }

    public func entry(_ operation: CloudOperation) throws -> ArrivalEntry {
      try taskLifetime?.check()
      guard operation.kind != .archive,
            CloudSyncBytes.hash(try CloudWire.canonical(operation.payload)) == operation.payloadHash else {
        throw CloudFailure.invalidRequest
      }
      let value = operation.payload.raw
      var projectId = operation.projectId
      let original = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(operation))
      var payload = NativeRPCValue.object([
        .init("row", .string(try row(operation))),
        .init("sourceId", .string(operation.source.sourceId)),
        .init("entityId", .string(operation.entityId)),
        .init("revision", .string(operation.revision)),
        .init("value", value),
        // The existing owner can validate/apply precisely the revision that originally travelled.
        .init("legacyOperation", original.raw)
      ])
      switch kind {
      case "seats":
        let fields = value["fields"].fields ?? value["record"].fields ?? value.fields ?? []
        let stamped = fields.map { field -> NativeRPCValue.Field in
          let stamp = value["stamps"][field.key].elements
          // Modern records retain the original field revision stamp. Legacy whole-row records use
          // their immutable source stamp; the legacy owner remains the authority on later merges.
          let at = stamp?.first ?? .number(Double(operation.createdAt))
          let by = stamp?.last?.string ?? operation.originDevice
          return .init(field.key, .object([.init("value", field.value), .init("changedAt", at), .init("by", .string(by))]))
        }
        let notes = try (value["collections"]["notes"].elements ?? []).map { note -> NativeRPCValue in
          guard let id = note.string ?? note["id"].string else { throw CloudFailure.invalidRequest }
          return .string(id)
        }
        payload = payload.setting("seatId", .string(operation.source.recordId))
          .setting("fields", .object(stamped)).setting("notes", .array(notes))
      case "settings":
        let fields = value["fields"].fields == nil ? value : value["fields"]
        var key = fields["key"].string == nil ? NativeRPCValue.string(operation.source.recordId) : fields["key"]
        if let parsed = BackendCloudKindsSettings.parse(operation.entityId), parsed.source == .project,
          let parts = CloudBrainSettings.projectParts(parsed.key) {
          projectId = projectId ?? parts.project
          key = .string(parts.key)
        }
        payload = payload.setting("scope", .string(projectId == nil ? "account" : "project"))
          .setting("key", key)
          .setting("value", fields["value"])
          .setting("changedAt", value["stamps"]["value"].elements?.first ?? .number(Double(operation.createdAt)))
          .setting("by", .string(value["stamps"]["value"].elements?.last?.string ?? operation.originDevice))
      case "tasks":
        guard let taskLinks else { throw CloudFailure.unavailable }
        let links = try taskLinks(operation)
        payload = payload.setting("taskId", .string(operation.source.recordId))
          .setting("fields", value["record"].fields != nil ? value["record"] : (value["fields"].fields == nil ? value : value["fields"]))
          .setting("comments", links.comments.raw)
          .setting("attachments", .array(links.attachments.map(NativeRPCValue.string)))
          .setting("runHistory", .array(links.runHistory.map(NativeRPCValue.string)))
      case "memory": break
      default: throw CloudFailure.invalidRequest
      }
      let bytes = try CloudWire.canonical(CloudValue(payload))
      let entry = try ArrivalEntry(kind: kind, recordId: operation.entityId, projectId: projectId,
        rootId: operation.rootId, versionId: operation.revision, parents: operation.parents,
        originDeviceId: operation.originDevice, modifiedAt: operation.createdAt, storageClass: .brain,
        keyEpoch: keyEpoch, platforms: [.macos, .windows, .ios, .android, .web],
        payloadType: "td-arrival-owned-record-1", payload: CloudValue(payload),
        rawBytes: ArrivalCounter(Int64(bytes.count)), rawSha256: CloudSyncBytes.hash(bytes), slices: [])
      try entry.validate()
      return entry
    }

    /// Only the matching legacy owner writes. In particular a past task run is never executed, and the
    /// task owner's arriving-assignment guard still applies. Supplements (files/history) use their own
    /// arrival sources, linked by the same stable task identity, rather than the old tiny file packs.
    public func apply(_ entry: ArrivalEntry, origin: CloudImportOrigin) async throws -> CloudVerification {
      try taskLifetime?.check()
      guard entry.kind == kind, entry.payloadType == "td-arrival-owned-record-1", entry.removed == nil else {
        throw CloudFailure.unsupportedFormat
      }
      let operation = try JSONDecoder().decode(CloudOperation.self,
        from: CloudWire.canonical(CloudValue(entry.payload.raw["legacyOperation"])))
      if atomicTaskWriter != nil { try BackendArrivalRecords.requireAtomicTaskWriter(operation) }
      let links: TaskLinks?
      if kind == "tasks" {
        func references(_ name: String) throws -> [String] {
          guard let values = entry.payload.raw[name].elements else { throw CloudFailure.invalidRequest }
          return try values.map { value in
            guard let id = value.string else { throw CloudFailure.invalidRequest }
            try CloudArrivalWire.stableId(id)
            return id
          }
        }
        guard entry.payload.raw["comments"].elements != nil else { throw CloudFailure.invalidRequest }
        links = try .init(comments: CloudValue(entry.payload.raw["comments"]),
          attachments: references("attachments"), runHistory: references("runHistory"))
      } else { links = nil }
      let incomingCapture: (@Sendable (CloudOperation) throws -> TaskLinks)?
      if let links { incomingCapture = { _ in links } } else { incomingCapture = nil }
      let expected = try Source(kind: kind, adapter: adapter, keyEpoch: entry.keyEpoch,
        taskLinks: incomingCapture, taskPlacement: taskPlacement, capture: capture,
        atomicTaskWriter: atomicTaskWriter, taskLifetime: taskLifetime).entry(operation)
      guard entry == expected else { throw CloudFailure.checksumMismatch }
      if let atomicTaskWriter {
        guard let links, let lifetime = CloudArrivalWriteLifetime.current ?? taskLifetime else {
          throw TaskWriterUnavailable.primary
        }
        try lifetime.check()
        // This call is the actual field-plus-links writer. The legacy placement callback is
        // deliberately absent from an atomic source, including when no TaskLocal was installed.
        let result = try await atomicTaskWriter(entry,
          try await adapter.validateIncoming([operation], files: []), origin, links, lifetime)
        try lifetime.check()
        try taskLifetime?.check()
        guard result.verified else { throw ArrivalReceiveFailure.ownerVerification }
        return result
      }
      let prepared = try await adapter.validateIncoming([operation], files: [])
      if let lifetime = CloudArrivalWriteLifetime.current {
        guard let lifetimeWriter else { throw ArrivalReceiveFailure.unsupportedPlacement }
        let result = try await lifetimeWriter(prepared, origin, lifetime)
        guard result.verified else { throw CloudFailure.unavailable }
        return result
      }
      let receipt = try await adapter.applyPrepared(prepared, origin: origin)
      let verification = try await adapter.verify(receipt)
      guard verification.verified else { throw CloudFailure.unavailable }
      if let links {
        guard let taskPlacement, try await taskPlacement(operation.entityId, links) else { throw CloudFailure.unavailable }
      }
      return verification
    }

    private func row(_ operation: CloudOperation) throws -> String {
      let rows = adapter.inventoryRows
      if let row = rows.first, rows.count == 1 { return row }
      if let row = operation.payload.raw["inventoryRow"].string, rows.contains(row) { return row }
      throw CloudFailure.invalidRequest
    }
  }

  /// The field-merged seat owner requires its instruction graph before its agent graph.
  public static func placementOrder(_ entry: ArrivalEntry) -> Int {
    if entry.kind == "seats", entry.recordId.hasPrefix("instruction:") { return 0 }
    // Task fields commit only after the actual attachment and stopped-run owners have receipts.
    return entry.kind == "tasks" && entry.payloadType == "td-arrival-owned-record-1" ? 2 : 1
  }

  public static func memory(adapter: any CloudDomainAdapter, keyEpoch: Int, capture: Capture? = nil) throws -> Source {
    let source = try Source(kind: "memory", adapter: adapter, keyEpoch: keyEpoch, capture: capture)
    guard let memory = adapter as? BackendCloudBrainMemory else { return source }
    return source.withLifetimeWriter { prepared, origin, lifetime in
      try await memory.arrivalApply(prepared, origin: origin, lifetime: lifetime)
    }
  }
  public static func memory(store: DeckMemoryStore, deviceId: String, row: String, snapshotRoot: URL, keyEpoch: Int) throws -> Source {
    let adapter = try BackendCloudBrainMemory(store: store, deviceId: deviceId, inventoryRow: row, snapshotRoot: snapshotRoot)
    return try memory(adapter: adapter, keyEpoch: keyEpoch, capture: memoryCapture(adapter: adapter))
  }
  public static func seats(adapter: any CloudDomainAdapter, keyEpoch: Int, capture: Capture? = nil) throws -> Source {
    try .init(kind: "seats", adapter: adapter, keyEpoch: keyEpoch, capture: capture)
  }
  public static func seats(owner: BackendTaskConfiguration, account: CloudBrainAgentsAccount, keyEpoch: Int, capture: Capture? = nil) throws -> Source {
    let adapter = BackendCloudBrainAgents.adapter(owner: owner, account: account)
    return try seats(adapter: adapter, keyEpoch: keyEpoch, capture: capture ?? recordCapture(kind: "seats", adapter: adapter, keyEpoch: keyEpoch, row: "I10", sourceId: "task-config-agents", domain: "agents") { cut in
      let current = try await adapter.snapshot(cut: cut)
      let revisions = try await owner.cloudAgentVersions()
      return try fullRecords(revisions, current: current, delegated: [
        "Kept in Cloud history but not restored on another Mac: connected-task definitions (reconnect there), import folder choices and pending profile reviews.",
        "Custom agents (custom-agents.json) and seat memory folders are not exported by this adapter."
      ])
    }).withLifetimeWriter { prepared, _, lifetime in
      try await owner.arrivalImport(prepared, account: account, lifetime: lifetime)
    }
  }
  public static func settings(adapter: any CloudDomainAdapter, keyEpoch: Int, capture: Capture? = nil) throws -> Source {
    try .init(kind: "settings", adapter: adapter, keyEpoch: keyEpoch, capture: capture)
  }
  /// This adapter delegates to BackendCloudKindsSettings.cloudRecords/cloudWrite through the existing
  /// record adapter, preserving personal/project settings and its field stamps in both host modes.
  public static func settings(owner: BackendCloudKindsSettings, store: CloudBrainAgentsStore,
                              account: CloudBrainAgentsAccount, origins: CloudBrainRecordOrigins, keyEpoch: Int, capture: Capture? = nil) throws -> Source {
    let adapter = try owner.adapter(store: store, account: account, origins: origins)
    return try settings(adapter: adapter, keyEpoch: keyEpoch, capture: capture ?? recordCapture(kind: "settings", adapter: adapter, keyEpoch: keyEpoch, row: "I21", sourceId: BackendCloudKindsSettings.sourceID, domain: "settings") { cut in
      // Read the owner first: captureLocal deliberately swallows a failed owner read for the legacy pump.
      // Arrival must not turn that failure into an exhaustive empty list.
      _ = try await owner.cloudRecords()
      _ = try await adapter.captureLocal()
      guard try await adapter.sourceInventory().allSatisfy({ $0.complete && $0.blockedReasons.isEmpty }) else { throw CloudFailure.unavailable }
      let records = try settingsRecords(store: store, account: account, origins: origins)
      return .init(cut: cut, operations: records, files: [], coverage: [])
    }).withLifetimeWriter { prepared, origin, lifetime in
      try lifetime.check()
      let receipt = try await adapter.applyPrepared(prepared, origin: origin)
      return try await adapter.verify(receipt)
    }
  }
  public static func tasks(adapter: any CloudDomainAdapter, keyEpoch: Int,
                           links: @escaping @Sendable (CloudOperation) throws -> TaskLinks,
                           place: @escaping @Sendable (String, TaskLinks) async throws -> Bool, capture: Capture? = nil) throws -> Source {
    try .init(kind: "tasks", adapter: adapter, keyEpoch: keyEpoch, taskLinks: links, taskPlacement: place, capture: capture)
  }
  public static func tasks(owner: BackendTaskStore, account: CloudBrainAgentsAccount,
                           projects: BackendPROJRegistry?, keyEpoch: Int,
                           links: @escaping @Sendable (CloudOperation) throws -> TaskLinks,
                           place: @escaping @Sendable (String, TaskLinks) async throws -> Bool, capture: Capture? = nil) throws -> Source {
    let adapter = BackendCloudBrainTasks.adapter(owner: owner, account: account, projects: projects)
    return try tasks(adapter: adapter, keyEpoch: keyEpoch, links: links, place: place, capture: capture ?? recordCapture(kind: "tasks", adapter: adapter, keyEpoch: keyEpoch, links: links, place: place, row: "I12", sourceId: "task-store", domain: "tasks") { cut in
      let current = try await adapter.snapshot(cut: cut)
      let revisions = try await owner.cloudTaskVersions()
      return try fullRecords(revisions, current: current, delegated: [
        "The task outbox, goals, routines, connected-task definitions, briefs and attachments are not exported by this adapter.",
        "Kept in Cloud history but not restored on another Mac: agent run totals, live runtime state and runs that were still working."
      ])
    })
  }

  /// The released field-merge owners use their account's node/payload store, not the older whole-row
  /// ledger. These are the default factories for that production registration; no injected cut is needed.
  public static func seats(owner: BackendCloudLeanAgents, store: CloudBrainAgentsStore,
    account: CloudBrainAgentsAccount, origins: CloudBrainRecordOrigins, keyEpoch: Int) throws -> Source {
    let adapter = try owner.adapter(store: store, account: account, origins: origins)
    return try seats(adapter: adapter, keyEpoch: keyEpoch,
      capture: recordCapture(kind: "seats", adapter: adapter, keyEpoch: keyEpoch, row: BackendCloudLeanAgents.inventoryRow, sourceId: BackendCloudLeanAgents.sourceID, domain: BackendCloudLeanAgents.domain) { cut in
        _ = try await owner.cloudRecords()
        _ = try await adapter.captureLocal()
        guard try await adapter.sourceInventory().allSatisfy({ $0.complete && $0.blockedReasons.isEmpty }) else { throw CloudFailure.unavailable }
        return .init(cut: cut, operations: try mergedRecords(store: store, account: account, origins: origins,
          domain: BackendCloudLeanAgents.domain, sourceId: BackendCloudLeanAgents.sourceID), files: [], coverage: [])
      }).withLifetimeWriter { prepared, origin, lifetime in
        try lifetime.check()
        let receipt = try await adapter.applyPrepared(prepared, origin: origin)
        return try await adapter.verify(receipt)
      }
  }

  public static func tasks(owner: BackendCloudKindsTasks, store: CloudBrainAgentsStore,
    account: CloudBrainAgentsAccount, origins: CloudBrainRecordOrigins, keyEpoch: Int,
    links: @escaping @Sendable (CloudOperation) throws -> TaskLinks,
    place: @escaping @Sendable (String, TaskLinks) async throws -> Bool) throws -> Source {
    let adapter = try owner.adapter(store: store, account: account, origins: origins)
    return try tasks(adapter: adapter, keyEpoch: keyEpoch, links: links, place: place,
      capture: recordCapture(kind: "tasks", adapter: adapter, keyEpoch: keyEpoch, links: links, place: place, row: BackendCloudKindsTasks.inventoryRow, sourceId: BackendCloudKindsTasks.sourceID, domain: BackendCloudKindsTasks.domain) { cut in
        _ = try await owner.cloudRecords()
        _ = try await adapter.captureLocal()
        guard try await adapter.sourceInventory().allSatisfy({ $0.complete && $0.blockedReasons.isEmpty }) else { throw CloudFailure.unavailable }
        return .init(cut: cut, operations: try mergedRecords(store: store, account: account, origins: origins,
          domain: BackendCloudKindsTasks.domain, sourceId: BackendCloudKindsTasks.sourceID), files: [], coverage: [])
      })
  }

  /// G43: source capture and reception use the same retained field owner and the live G38
  /// original-link supplier. G37 owns the atomic transaction, including its durable readback.
  /// `lifetime` belongs to this source attachment; an applying account supplies its own lifetime.
  public static func tasks(owner: BackendCloudKindsTasks, store: CloudBrainAgentsStore,
    account: CloudBrainAgentsAccount, origins: CloudBrainRecordOrigins, keyEpoch: Int,
    links: BackendArrivalE2Tasks.Links,
    lifetime: CloudArrivalWriteLifetime) throws -> Source {
    try lifetime.check()
    guard keyEpoch > 0 else { throw CloudFailure.invalidRequest }
    guard store.file.standardizedFileURL.path.contains("/cloud/" + account.subjectHash + "/") else {
      throw CloudFailure.unsafeConfiguration
    }
    let adapter = try owner.adapter(store: store, account: account, origins: origins)
    let original: @Sendable (CloudOperation) throws -> TaskLinks = { operation in
      try lifetime.check()
      try requireAtomicTaskWriter(operation)
      return try links.original(operation)
    }
    let writer: Source.AtomicTaskWriter = { entry, prepared, origin, incoming, accountLifetime in
      guard prepared.files.isEmpty, prepared.operations.count == 1,
        prepared.operations.first == (try BackendArrivalB9KeeperTransactions.operation(entry)) else {
        throw CloudFailure.checksumMismatch
      }
      try BackendArrivalE2Tasks.validate(incoming)
      let lease: BackendArrivalW8Delete.Lease
      if let current = BackendArrivalB9KeeperTransactions.lease {
        // Keep a caller's original grant/expected-entry lease. There is no API for adding
        // another attachment to an opaque lease; refuse that combination rather than replace it.
        guard current.account === accountLifetime, lifetime === accountLifetime else {
          throw BackendArrivalW8Delete.Failure.invalidAuthority
        }
        lease = current
      } else {
        // The owner may compare a retained parent while applying this exact incoming entry.
        // Scope remains one record; the owner's original/head comparison stays authoritative.
        lease = .init(account: accountLifetime, attachment: lifetime,
          allowed: { BackendArrivalW8Delete.identity($0) == BackendArrivalW8Delete.identity(entry) })
      }
      return try await BackendArrivalB9KeeperTransactions.$lease.withValue(lease) {
        try lease.require([entry])
        try lease.check()
        try await links.check()
        try lease.require([entry])
        guard try await links.ready(entry.recordId, incoming) else { throw CloudFailure.unavailable }
        try lease.check()
        try lease.require([entry])
        let result = try await BackendArrivalB9KeeperTransactions.$expected.withValue([entry]) {
          try await CloudArrivalWriteLifetime.$current.withValue(accountLifetime) {
            try await owner.arrivalApply(prepared, origin: origin, links: incoming, lifetime: accountLifetime)
          }
        }
        try lease.check()
        try lease.require([entry])
        guard result.verified, try await links.verify(entry.recordId, incoming) else {
          throw ArrivalReceiveFailure.ownerVerification
        }
        try lease.check()
        try lease.require([entry])
        return result
      }
    }
    let capture = try recordCapture(kind: "tasks", adapter: adapter, keyEpoch: keyEpoch,
      links: original, atomicTaskWriter: writer, taskLifetime: lifetime,
      row: BackendCloudKindsTasks.inventoryRow, sourceId: BackendCloudKindsTasks.sourceID,
      domain: BackendCloudKindsTasks.domain) { cut in
        try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
          try lifetime.check()
          try await links.check()
          // cloudRecords' legacy projection substitutes [] for an unreadable project list.
          // The same owner's read-only context explicitly distinguishes that from true zero.
          let context = await owner.cloudContext()
          guard context != "projects:?" else { throw CloudFailure.unavailable }
          // The existing full-record cut is authoritative. Never filter a failed or unsupported
          // owner out of a complete inventory, or reconstruct an old link revision from today's row.
          let current = try await owner.cloudRecords()
          for entity in current.keys.sorted() { try requireAtomicTaskWriter(entity) }
          _ = try await adapter.captureLocal()
          guard try await adapter.sourceInventory().allSatisfy({ $0.complete && $0.blockedReasons.isEmpty }) else {
            throw CloudFailure.unavailable
          }
          let operations = try mergedRecords(store: store, account: account, origins: origins,
            domain: BackendCloudKindsTasks.domain, sourceId: BackendCloudKindsTasks.sourceID)
          try await links.check()
          try lifetime.check()
          guard await owner.cloudContext() == context else { throw CloudFailure.unavailable }
          return .init(cut: cut, operations: operations, files: [], coverage: [])
        }
      }
    return try Source(kind: "tasks", adapter: adapter, keyEpoch: keyEpoch, taskLinks: original,
      capture: capture, atomicTaskWriter: writer, taskLifetime: lifetime)
  }

  private static func requireAtomicTaskWriter(_ operation: CloudOperation) throws {
    guard operation.domain == BackendCloudKindsTasks.domain,
      operation.source.sourceId == BackendCloudKindsTasks.sourceID,
      operation.source.recordId == operation.entityId else { throw CloudFailure.invalidRequest }
    try requireAtomicTaskWriter(operation.entityId)
  }

  private static func requireAtomicTaskWriter(_ entity: String) throws {
    if BackendCloudKindsTasks.crmKind.id(of: entity) != nil { throw TaskWriterUnavailable.crm }
    if BackendCloudKindsTasks.systemKind.id(of: entity) != nil { throw TaskWriterUnavailable.system }
    if BackendCloudKindsTasks.linkKind.id(of: entity) != nil { throw TaskWriterUnavailable.link }
    guard let id = BackendCloudKindsTasks.kind.id(of: entity), BackendCloudKindsTasks.identity(id) != nil else {
      throw TaskWriterUnavailable.primary
    }
  }

  private actor Reader {
    let source: Source
    var iterator: AsyncThrowingStream<CloudDomainSnapshot, Error>.Iterator
    let expected: [String: CloudSourceInventory]
    var coverage: [String: CloudCoverage] = [:]
    var observed: [String: Set<String>] = [:]
    init(source: Source, pages: AsyncThrowingStream<CloudDomainSnapshot, Error>, expected: [String: CloudSourceInventory]) {
      self.source = source
      self.expected = expected
      iterator = pages.makeAsyncIterator()
    }
    func next() async throws -> Page? {
      try source.taskLifetime?.check()
      var pull = iterator
      let next = try await pull.next(isolation: self)
      try source.taskLifetime?.check()
      guard let page = next else {
        guard Set(expected.keys) == Set(coverage.keys), coverage.values.allSatisfy(\.complete) else { throw CloudFailure.unavailable }
        guard coverage.allSatisfy({ (observed[$0.key]?.count ?? 0) == $0.value.items
          && expected[$0.key]?.items == $0.value.items && expected[$0.key]?.bytes == $0.value.bytes }) else { throw CloudFailure.unavailable }
        return nil
      }
      iterator = pull
      // File-bearing adapters belong to BackendArrivalProjects, never to this logical record seam.
      guard page.files.isEmpty else { throw CloudFailure.unsupportedFormat }
      for item in page.coverage {
        let key = item.inventoryRow + ":" + item.sourceId
        guard coverage[key] == nil else { throw CloudFailure.idReused }
        coverage[key] = item
      }
      let entries = try page.operations.map(source.entry)
      for (operation, entry) in zip(page.operations, entries) {
        guard let row = entry.payload.raw["row"].string else { throw CloudFailure.invalidRequest }
        let key = row + ":" + operation.source.sourceId
        guard expected[key] != nil else { throw CloudFailure.unavailable }
        observed[key, default: []].insert(operation.entityId + "\n" + operation.revision)
      }
      return .init(entries: entries, coverage: page.coverage)
    }
  }
}

// These conversions are called only with the released delete owner's captured action.
// Scans never synthesize an intent, and plaintext places remain inside the sealed entry.
extension BackendArrivalRecords {
  public static func catalogDeleteIntent(_ intent: CloudDeleteIntent,
    removals: [ArrivalDeleteIntent.Removal]) throws -> ArrivalDeleteIntent {
    let result = ArrivalDeleteIntent(scope: intent.scope.rawValue, by: intent.by.rawValue, mac: intent.mac.lowercased(),
      session: intent.session, agent: intent.agent, at: intent.at, group: intent.group.lowercased(), removals: removals)
    try result.validate()
    return result
  }
  public static func sealedRemoval(_ intent: CloudDeleteIntent, kind: String) throws -> ArrivalRemoval {
    _ = try catalogDeleteIntent(intent, removals: [.init(kind: kind, projectId: nil, items: try .init(1))])
    return .init(intentId: intent.group.lowercased(), by: intent.by.rawValue, at: intent.at,
      scope: intent.scope.rawValue, mac: intent.mac.lowercased(), session: intent.session,
      agent: intent.agent, group: intent.group.lowercased(), place: CloudValue(.string(intent.place)))
  }
  public static func localDisposition(_ mark: CloudDeleteMark?, syncEnabled: Bool) -> ArrivalLocalDisposition {
    if !syncEnabled { return .syncOff }
    switch mark?.mark {
    case .notOnThisMac: return .notOnThisDevice
    case .onlyOnThisMac: return .onlyOnThisDevice
    case nil: return .required
    }
  }
}

extension BackendArrivalRecords {
  /// A cut is pinned before its inventory is exposed. Inventory and pages must describe the same set,
  /// including revisions which the legacy sender has already handed over or received from another Mac.
  private static func recordCapture(kind: String, adapter: any CloudDomainAdapter, keyEpoch: Int,
    links: (@Sendable (CloudOperation) throws -> TaskLinks)? = nil,
    place: (@Sendable (String, TaskLinks) async throws -> Bool)? = nil,
    atomicTaskWriter: Source.AtomicTaskWriter? = nil, taskLifetime: CloudArrivalWriteLifetime? = nil,
    row: String, sourceId: String, domain: String,
    read: @escaping @Sendable (CloudSnapshotCut) async throws -> CloudDomainSnapshot) throws -> Capture {
    let measure = try Source(kind: kind, adapter: adapter, keyEpoch: keyEpoch, taskLinks: links,
      taskPlacement: place, atomicTaskWriter: atomicTaskWriter, taskLifetime: taskLifetime)
    let reader = RecordCapture(row: row, sourceId: sourceId, domain: domain, measure: measure, read: read)
    return .init(inventory: { try await reader.inventory() }, pages: { await reader.pages(cut: $0) })
  }

  private actor RecordCapture {
    let row: String, sourceId: String, domain: String
    let read: @Sendable (CloudSnapshotCut) async throws -> CloudDomainSnapshot
    let measure: Source
    var saved: CloudDomainSnapshot?
    init(row: String, sourceId: String, domain: String, measure: Source,
      read: @escaping @Sendable (CloudSnapshotCut) async throws -> CloudDomainSnapshot) {
      self.row = row; self.sourceId = sourceId; self.domain = domain; self.measure = measure; self.read = read
    }
    func load(_ cut: CloudSnapshotCut) async throws -> CloudDomainSnapshot {
      saved = nil
      let value = try await read(cut)
      guard value.files.isEmpty else { throw CloudFailure.unsupportedFormat }
      var unique: [String: CloudOperation] = [:]
      for op in value.operations {
        guard op.source.sourceId == sourceId, op.domain == domain, op.kind != .archive,
          CloudSyncBytes.hash(try CloudWire.canonical(op.payload)) == op.payloadHash else { throw CloudFailure.invalidRequest }
        let key = op.entityId + "\n" + op.revision
        if let old = unique[key], old != op { throw CloudFailure.idReused }
        unique[key] = op
      }
      let operations = unique.values.sorted { ($0.createdAt, $0.entityId, $0.revision) < ($1.createdAt, $1.entityId, $1.revision) }
      let bytes = try operations.reduce(Int64(0)) { sum, op in
        let (total, overflow) = sum.addingReportingOverflow(try measure.entry(op).rawBytes.value)
        guard !overflow else { throw CloudFailure.invalidRequest }
        return total
      }
      let reasons = value.coverage.flatMap(\.blockedReasons)
      guard value.coverage.allSatisfy(\.complete), reasons.isEmpty else { throw CloudFailure.unavailable }
      let snapshot = CloudDomainSnapshot(cut: cut, operations: operations, files: [], coverage: [
        .init(sourceId: sourceId, inventoryRow: row, complete: true, items: operations.count, bytes: bytes,
          blockedReasons: [], exclusions: value.coverage.flatMap(\.exclusions))
      ])
      saved = snapshot
      return snapshot
    }
    func inventory() async throws -> [CloudSourceInventory] {
      let snapshot = try await load(.init(snapshotId: UUID().uuidString.lowercased(), at: CloudSyncBytes.now(), watermarks: [:]))
      return snapshot.coverage.map { .init(sourceId: $0.sourceId, inventoryRow: $0.inventoryRow, domain: domain,
        items: $0.items, bytes: $0.bytes, complete: $0.complete, blockedReasons: $0.blockedReasons, exclusions: $0.exclusions) }
    }
    func pages(cut: CloudSnapshotCut) async -> AsyncThrowingStream<CloudDomainSnapshot, Error> {
      do {
        let snapshot: CloudDomainSnapshot
        if let saved { snapshot = .init(cut: cut, operations: saved.operations, files: [], coverage: saved.coverage) }
        else { snapshot = try await load(cut) }
        saved = nil
        let pages = RecordPages(snapshot)
        return AsyncThrowingStream(unfolding: { await pages.next() })
      } catch {
        return AsyncThrowingStream { $0.finish(throwing: error) }
      }
    }
  }

  private actor RecordPages {
    let snapshot: CloudDomainSnapshot
    var offset = 0
    var ended = false
    init(_ snapshot: CloudDomainSnapshot) { self.snapshot = snapshot }
    func next() -> CloudDomainSnapshot? {
      guard !ended else { return nil }
      let end = min(offset + 128, snapshot.operations.count)
      let operations = Array(snapshot.operations[offset..<end])
      offset = end
      ended = end == snapshot.operations.count
      return .init(cut: snapshot.cut, operations: operations, files: [], coverage: ended ? snapshot.coverage : [])
    }
  }

  private static func fullRecords(_ revisions: [CloudOperation], current: CloudDomainSnapshot,
    delegated: Set<String>) throws -> CloudDomainSnapshot {
    // An archive was the old local-absence marker, not an authorised account deletion. Its preceding
    // content stays held; the marker itself cannot become an Arrival removal or a newly authored put.
    guard !current.coverage.isEmpty else { throw CloudFailure.unavailable }
    let operations = revisions.filter { $0.kind != .archive }
    for coverage in current.coverage {
      let held = Set(operations.filter { $0.source.sourceId == coverage.sourceId }.map(\.source.recordId))
      guard held.count >= coverage.items else { throw CloudFailure.unavailable }
    }
    let coverage = current.coverage.map { item in
      let reasons = item.blockedReasons.filter { reason in
        // A complete held cut includes divergent/unshown revisions. Those legacy placement notices
        // do not mean bytes are missing; unreadable, refused and foreign-source notices still block.
        let placementOnly = [
          " record(s) have two versions kept; choose one to continue editing.",
          " Cloud record(s) are kept in history but not shown on this Mac."
        ].contains { suffix in
          reason.hasSuffix(suffix) && Int(reason.dropLast(suffix.count)).map { $0 > 0 } == true
        }
        return !delegated.contains(reason) && !placementOnly
          && !(item.items == 0 && reason == "No records were exported; this source is not verified complete.")
      }
      return CloudCoverage(sourceId: item.sourceId, inventoryRow: item.inventoryRow, complete: reasons.isEmpty,
        items: item.items, bytes: item.bytes, blockedReasons: reasons,
        exclusions: item.exclusions + item.blockedReasons.filter { delegated.contains($0) })
    }
    return .init(cut: current.cut, operations: operations, files: [], coverage: coverage)
  }

  private static func settingsRecords(store: CloudBrainAgentsStore, account: CloudBrainAgentsAccount,
    origins: CloudBrainRecordOrigins) throws -> [CloudOperation] {
    try mergedRecords(store: store, account: account, origins: origins, domain: "settings", sourceId: BackendCloudKindsSettings.sourceID)
  }

  private static func mergedRecords(store: CloudBrainAgentsStore, account: CloudBrainAgentsAccount,
    origins: CloudBrainRecordOrigins, domain: String, sourceId: String) throws -> [CloudOperation] {
    guard store.file.standardizedFileURL.path.contains("/cloud/" + account.subjectHash + "/") else { throw CloudFailure.unsafeConfiguration }
    if case .replacedDamaged = store.opening { throw CloudFailure.unavailable }
    // The released store's public pending-own reader omits imported, already-handed and held records.
    // This read-only transaction reads its documented node/payload schema without opening a second writer.
    let db = try DeckMemoryDatabase(path: store.file.path, readOnly: true)
    defer { db.close() }
    try db.exec("BEGIN")
    defer { try? db.exec("ROLLBACK") }
    guard let schema = try db.first("PRAGMA user_version")?.int(0), [1, 2].contains(schema) else { throw CloudFailure.unsupportedFormat }
    let nodes = try db.rows("""
      SELECT n.op_id,n.entity,n.parents,n.device,n.time,p.version
      FROM node n LEFT JOIN payload p ON p.op_id=n.op_id
      WHERE n.domain=? ORDER BY n.time,n.op_id
      """, [.text(domain)])
    let known = Set(nodes.map { $0.text(0) })
    return try nodes.compactMap { row in
      let entity = row.text(1)
      if origins.belongsElsewhere(domain: domain, entity: entity, account: account.subjectHash) { return nil }
      // Never rebuild a pruned payload from today's visible setting: that would change its stamps and
      // silently lose retained fields. Its catalog stays unknown until the original revision is available.
      guard let data = row.data(5), let id = row.string(0), let device = row.string(3), let parents = row.string(2) else {
        throw CloudFailure.unavailable
      }
      let parentIds = try JSONDecoder().decode([String].self, from: Data(parents.utf8))
      guard Set(parentIds).isSubset(of: known) else { throw CloudFailure.unavailable }
      let value = try NativeRPCValue.parseJSON(data)
      _ = try CloudBrainMergeVersion(payload: value)
      let payload = CloudValue(value)
      return CloudOperation(v: 1, opId: id, originDevice: device, domain: domain, entityId: entity, revision: id,
        parents: parentIds, kind: .put,
        source: .init(sourceId: sourceId, recordId: entity), createdAt: row.int(4),
        payload: payload, payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(payload)))
    }
  }

  fileprivate static func memoryCapture(adapter: BackendCloudBrainMemory) -> Capture {
    let reader = MemoryCapture(adapter: adapter)
    return .init(inventory: { try await reader.inventory() }, pages: { await reader.pages(cut: $0) })
  }

  private actor MemoryCapture {
    let adapter: BackendCloudBrainMemory
    var inventoryRow: CloudSourceInventory?
    var preparedFile: URL?
    init(adapter: BackendCloudBrainMemory) { self.adapter = adapter }
    deinit {
      if let preparedFile { try? FileManager.default.removeItem(at: preparedFile.deletingLastPathComponent()) }
    }
    func prepare(_ cut: CloudSnapshotCut) async throws -> URL {
      inventoryRow = nil
      if let preparedFile { try FileManager.default.removeItem(at: preparedFile.deletingLastPathComponent()) }
      preparedFile = nil
      let store = await adapter.store
      let row = await adapter.row
      let snapshotRoot = await adapter.snapshotRoot
      try await store.arrivalRecordsPreflight(row: row, snapshotRoot: snapshotRoot)
      // Record every pending journal version first, including a replaced value no longer on disk.
      // Reading this feed does not advance its durable sending cursor or prune the journal.
      var cursor: String?
      while let change = try await adapter.localChange(after: cursor) {
        try Task.checkCancellation()
        cursor = change.cursor
      }
      let workingCut = CloudSnapshotCut(snapshotId: UUID().uuidString.lowercased(), at: cut.at, watermarks: cut.watermarks)
      do {
        for try await page in await adapter.snapshotPages(cut: workingCut) {
          guard page.files.isEmpty, page.coverage.allSatisfy(\.complete) else { throw CloudFailure.unavailable }
        }
        try await store.arrivalVerifyCurrentCut(workingCut.snapshotId, row: row)
        try await store.arrivalFinishCurrentCut(workingCut.snapshotId)
      } catch {
        try await store.arrivalFinishCurrentCut(workingCut.snapshotId)
        throw error
      }
      let file = try await store.arrivalRecordsCopy(row: row, id: UUID().uuidString.lowercased())
      preparedFile = file
      let counts = try await memoryCounts(file: file, row: row, adapter: adapter)
      inventoryRow = .init(sourceId: "memory/" + row, inventoryRow: row, domain: CloudBrainMemoryFormat.domain(row),
        items: counts.items, bytes: counts.bytes, complete: true, blockedReasons: [])
      return file
    }
    func inventory() async throws -> [CloudSourceInventory] {
      _ = try await prepare(.init(snapshotId: UUID().uuidString.lowercased(), at: CloudSyncBytes.now(), watermarks: [:]))
      guard let inventoryRow else { throw CloudFailure.unavailable }
      return [inventoryRow]
    }
    func pages(cut: CloudSnapshotCut) async -> AsyncThrowingStream<CloudDomainSnapshot, Error> {
      do {
        let file: URL
        if let preparedFile { file = preparedFile } else { file = try await prepare(cut) }
        preparedFile = nil
        guard let inventoryRow else { throw CloudFailure.unavailable }
        let pages = MemoryPages(store: await adapter.store, file: file, cut: cut, inventory: inventoryRow)
        return AsyncThrowingStream(unfolding: { try await pages.next() })
      } catch { return AsyncThrowingStream { $0.finish(throwing: error) } }
    }
  }

  private static func memoryCounts(file: URL, row: String, adapter: BackendCloudBrainMemory) async throws -> (items: Int, bytes: Int64) {
    let db = try DeckMemoryDatabase(path: file.path, readOnly: true)
    defer { db.close() }
    // keyEpoch is outside the canonical payload being measured; no record/key is made by this source.
    let measure = try Source(kind: "memory", adapter: adapter, keyEpoch: 1)
    let store = await adapter.store
    var last = "", items = 0
    var bytes: Int64 = 0
    while true {
      let page = try db.rows("SELECT op_id,operation,op_hash FROM cloud_memory_parts WHERE inventory=? AND op_id>? ORDER BY op_id LIMIT 128", [.text(row), .text(last)])
      for item in page {
        guard let data = item.data(1) else { throw CloudFailure.unavailable }
        let operation = try JSONDecoder().decode(CloudOperation.self, from: data)
        guard operation.opId == item.text(0), CloudSyncBytes.hash(try CloudWire.canonical(operation)) == item.text(2) else {
          throw CloudFailure.checksumMismatch
        }
        _ = try await store.cloudValidatePart(operation, row: row)
        let (total, overflow) = bytes.addingReportingOverflow(try measure.entry(operation).rawBytes.value)
        guard !overflow else { throw CloudFailure.invalidRequest }
        bytes = total
        items += 1
      }
      guard let tail = page.last else { return (items, bytes) }
      last = tail.text(0)
    }
  }

  private actor MemoryPages {
    let store: DeckMemoryStore
    let file: URL, cut: CloudSnapshotCut, inventory: CloudSourceInventory
    var last: String = ""
    var ended = false
    init(store: DeckMemoryStore, file: URL, cut: CloudSnapshotCut, inventory: CloudSourceInventory) {
      self.store = store; self.file = file; self.cut = cut; self.inventory = inventory
    }
    deinit { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    func next() async throws -> CloudDomainSnapshot? {
      guard !ended else { return nil }
      let db = try DeckMemoryDatabase(path: file.path, readOnly: true)
      defer { db.close() }
      let rows = try db.rows("SELECT op_id,operation,op_hash FROM cloud_memory_parts WHERE inventory=? AND op_id>? ORDER BY op_id LIMIT 128",
        [.text(inventory.inventoryRow), .text(last)])
      let operations = try rows.map { row -> CloudOperation in
        guard let data = row.data(1) else { throw CloudFailure.unavailable }
        let op = try JSONDecoder().decode(CloudOperation.self, from: data)
        guard op.opId == row.text(0), CloudSyncBytes.hash(try CloudWire.canonical(op)) == row.text(2),
          op.source.sourceId == inventory.sourceId,
          op.domain == inventory.domain, CloudSyncBytes.hash(try CloudWire.canonical(op.payload)) == op.payloadHash else {
          throw CloudFailure.checksumMismatch
        }
        return op
      }
      for operation in operations { _ = try await store.cloudValidatePart(operation, row: inventory.inventoryRow) }
      if let tail = rows.last { last = tail.text(0) }
      ended = rows.count < 128
      return .init(cut: cut, operations: operations, files: [], coverage: ended ? [
        .init(sourceId: inventory.sourceId, inventoryRow: inventory.inventoryRow, complete: true,
          items: inventory.items, bytes: inventory.bytes, blockedReasons: [])
      ] : [])
    }
  }
}

extension DeckMemoryStore {
  fileprivate func arrivalRecordsPreflight(row: String, snapshotRoot: URL) throws {
    guard let state = cloudStateRoot,
      snapshotRoot.standardizedFileURL.path == state.appendingPathComponent("snapshots").standardizedFileURL.path else {
      throw CloudFailure.unsafeConfiguration
    }
    guard !closed, cloudMemoryEnabled, !cloudCaptureLost, try cloudAttached(), cloudMemoryRootAvailable(),
      cloudEnabledRows?.contains(row) ?? true, try cloudSchemaMismatches().isEmpty else { throw CloudFailure.unavailable }
    // Do this before the legacy exporter: a missing original operation must not be silently restamped.
    try arrivalValidateHeldRecords(row: row)
  }

  fileprivate func arrivalVerifyCurrentCut(_ id: String, row: String) throws {
    guard let snapshot = cloudMemorySnapshots[BackendCloudBrainMemoryHash.uuid(id)] else { throw CloudFailure.unavailable }
    for path in snapshot.files where (path.hasPrefix("prior-roots/") ? "I06" : DeckMemoryCloudSchema.fileRow(path)) == row {
      let file = try DeckMemoryCloudSchema.safePath(path, root: snapshot.root)
      guard FileManager.default.fileExists(atPath: file.path) else { throw CloudFailure.unavailable }
    }
  }

  fileprivate func arrivalFinishCurrentCut(_ id: String) throws {
    let key = BackendCloudBrainMemoryHash.uuid(id)
    guard let snapshot = cloudMemorySnapshots[key], let state = cloudStateRoot else { return }
    guard snapshot.root.standardizedFileURL.path == state.appendingPathComponent("snapshots/" + key).standardizedFileURL.path else {
      throw CloudFailure.unsafeConfiguration
    }
    if let reader = cloudSnapshotReaders.removeValue(forKey: snapshot.root.standardizedFileURL.path) { reader.close() }
    try FileManager.default.removeItem(at: snapshot.root)
    cloudMemorySnapshots[key] = nil
    try db.run("DELETE FROM cloud_memory_control WHERE key=?", [.text("snapshotHash:" + key)])
  }

  /// Take an immutable copy on the owning actor after its normal current/journal export. This includes
  /// received parts, old own parts and Bin versions; it neither changes marks nor advances a sender.
  fileprivate func arrivalRecordsCopy(row: String, id: String) throws -> URL {
    guard !closed, cloudMemoryEnabled, !cloudCaptureLost, try cloudAttached(), try cloudSchemaMismatches().isEmpty else {
      throw CloudFailure.unavailable
    }
    guard let state = cloudStateRoot, UUID(uuidString: id) != nil else { throw CloudFailure.unsafeConfiguration }
    // The legacy activation prunes snapshots/. Arrival's active reader must not be one of its cuts.
    let folder = state.appendingPathComponent("arrival-captures/" + id, isDirectory: true)
    try arrivalValidateHeldRecords(row: row)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent(row + "-records.sqlite")
    // Publish once. A retry or a second reader of the same cut never overwrites an active reader's copy.
    if FileManager.default.fileExists(atPath: file.path) { return file }
    let staging = folder.appendingPathComponent(UUID().uuidString.lowercased() + ".sqlite")
    defer { try? FileManager.default.removeItem(at: staging) }
    try db.cloudBackup(to: staging, schema: "cloud")
    try FileManager.default.moveItem(at: staging, to: file)
    return file
  }

  private func arrivalValidateHeldRecords(row: String) throws {
    let keeper = try cloudKeeper()
    for item in try keeper.versions(kind: Self.oneRuleKind) where
      DeckMemoryCloudSchema.fileRow(String(item.itemKey.dropFirst("memory:".count))) == row {
      guard let revision = try keeper.revision(itemKey: item.itemKey, sha256: item.sha256),
        try db.first("SELECT 1 FROM cloud_memory_parts WHERE store_id=? AND resource_key=? AND revision=? AND inventory=? LIMIT 1",
          [.text(revision.storeId), .text(revision.resourceKey), .text(revision.revision), .text(row)]) != nil else {
        // A keeper value without its original operation cannot safely be reauthored as an older revision.
        throw CloudFailure.unavailable
      }
      guard let bytes = keeper.content(kind: item.kind, sha256: item.sha256), Int64(bytes.count) == item.bytes else { throw CloudFailure.unavailable }
    }
    for item in try keeper.binAll(kind: Self.oneRuleKind) where DeckMemoryCloudSchema.fileRow(item.path) == row {
      guard let bytes = keeper.content(kind: item.kind, sha256: item.sha256), Int64(bytes.count) == item.bytes,
        try db.first("SELECT 1 FROM cloud_memory_parts WHERE content_hash=? AND inventory=? LIMIT 1", [.text(item.sha256), .text(row)]) != nil else {
        throw CloudFailure.unavailable
      }
    }
    // The version table also holds staged/imported revisions. Every part of every held resource must
    // exist; a partial incoming record is waiting, never a smaller complete inventory.
    let missing = try db.first("""
      SELECT 1 FROM cloud_memory_versions v WHERE v.inventory=? AND
        (SELECT COUNT(DISTINCT p.part) FROM cloud_memory_parts p WHERE p.store_id=v.store_id
          AND p.resource_key=v.resource_key AND p.revision=v.revision) <
        MAX(1,(length(v.body)+? - 1)/?) LIMIT 1
      """, [.text(row), .int(Int64(CloudBrainMemoryFormat.partBytes)), .int(Int64(CloudBrainMemoryFormat.partBytes))])
    let partial = try db.first("""
      SELECT 1 FROM cloud_memory_parts WHERE inventory=? GROUP BY store_id,resource_key,revision
      HAVING COUNT(DISTINCT part) != MAX(total) OR MIN(total) != MAX(total)
        OR MIN(bytes) != MAX(bytes) OR MIN(part) != 0 OR MAX(part) != MAX(total)-1 LIMIT 1
      """, [.text(row)])
    guard missing == nil, partial == nil else { throw CloudFailure.unavailable }
  }
}

// The memory adapter's default entry point is complete too; callers do not need a special Capture.
extension BackendCloudBrainMemory: BackendArrivalRecordCapturing {
  public nonisolated var arrivalRecordCapture: BackendArrivalRecords.Capture {
    BackendArrivalRecords.memoryCapture(adapter: self)
  }
}
